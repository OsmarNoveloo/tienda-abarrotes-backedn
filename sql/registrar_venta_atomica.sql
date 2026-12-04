-- Ejecutar en el SQL editor de Supabase (proyecto de producción).
--
-- Guarda una venta del POS completa (venta + detalle + pagos + inventario + crédito) en UNA
-- sola transacción: o se guarda todo o no se guarda nada. Antes cada parte se insertaba por
-- separado; si la conexión se caía a la mitad quedaba la venta sin su crédito/detalle, y al
-- reenviarla desde la cola offline el backend veía el folio, la daba por buena y el crédito
-- se perdía (o la venta se quedaba atorada en "sincronizando").
--
-- Es idempotente por folio: si la venta ya existe (porque un envío anterior sí llegó) no la
-- duplica, y si le falta alguna parte (ventas que quedaron a medias antes de este cambio) se la
-- completa. Si el folio lo tiene OTRA venta distinta, se guarda con folio "-2", "-3", ...
-- en lugar de rechazarla, para que nunca se quede atorada en la cola.
--
-- POST /ventas usa esta función en cuanto exista; mientras no se ejecute este script sigue
-- funcionando con el método anterior.

create or replace function registrar_venta(
  p_venta jsonb,
  p_detalle jsonb default '[]'::jsonb,
  p_pagos jsonb default '[]'::jsonb,
  p_movimientos jsonb default '[]'::jsonb,
  p_credito jsonb default null
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v ventas%rowtype;
  v_folio text := nullif(p_venta->>'folio', '');
  v_candidato text;
  v_creada boolean := false;
  v_intento int := 1;
  v_ahora timestamp := (now() at time zone 'America/Mexico_City');
begin
  loop
    v_candidato := case when v_intento = 1 then v_folio else v_folio || '-' || v_intento end;

    if v_candidato is not null then
      -- Serializa los envíos simultáneos del mismo folio (ej. dos pestañas reintentando a la vez)
      perform pg_advisory_xact_lock(hashtext('registrar_venta:' || v_candidato));
      select * into v from ventas where folio = v_candidato limit 1 for update;
    end if;

    if v_candidato is null or not found then
      insert into ventas (caja_sesion_id, usuario_id, folio, subtotal, descuento, impuesto, total, estado, observacion, fecha_venta)
      select
        -- Si la caja ya no existe se guarda sin caja en lugar de rechazar la venta
        case when exists (select 1 from caja_sesiones cs where cs.id = r.caja_sesion_id) then r.caja_sesion_id end,
        r.usuario_id,
        v_candidato,
        coalesce(r.subtotal, r.total),
        coalesce(r.descuento, 0),
        coalesce(r.impuesto, 0),
        r.total,
        r.estado,
        r.observacion,
        coalesce(r.fecha_venta, v_ahora)
      from jsonb_populate_record(null::ventas, p_venta) r
      returning * into v;
      v_creada := true;
      exit;
    end if;

    -- Es la misma venta reenviada: se completa abajo lo que le falte
    exit when v.total = (p_venta->>'total')::numeric
          and v.usuario_id::text = (p_venta->>'usuario_id');

    -- El folio lo tiene otra venta: se prueba con el siguiente sufijo
    v_intento := v_intento + 1;
    if v_intento > 50 then
      raise exception 'No se encontró un folio libre para la venta %', v_folio;
    end if;
  end loop;

  -- Detalle (se omiten renglones de productos que ya no existen para no atorar la venta)
  if jsonb_array_length(coalesce(p_detalle, '[]'::jsonb)) > 0
     and not exists (select 1 from venta_detalle where venta_id = v.id) then
    insert into venta_detalle (venta_id, producto_id, cantidad, precio_unitario, descuento, subtotal, costo_unitario)
    select v.id, d.producto_id, d.cantidad, d.precio_unitario, coalesce(d.descuento, 0),
           coalesce(d.subtotal, round(d.cantidad * d.precio_unitario, 2)), d.costo_unitario
    from jsonb_populate_recordset(null::venta_detalle, p_detalle) d
    where exists (select 1 from productos p where p.id = d.producto_id);
  end if;

  -- Pagos
  if jsonb_array_length(coalesce(p_pagos, '[]'::jsonb)) > 0
     and not exists (select 1 from venta_pagos where venta_id = v.id) then
    insert into venta_pagos (venta_id, metodo_pago_id, monto, referencia, creado_en)
    select v.id, pg.metodo_pago_id, pg.monto, pg.referencia, coalesce(pg.creado_en, v_ahora)
    from jsonb_populate_recordset(null::venta_pagos, p_pagos) pg;
  end if;

  -- Salidas de inventario
  if jsonb_array_length(coalesce(p_movimientos, '[]'::jsonb)) > 0
     and not exists (
       select 1 from inventario_movimientos
       where referencia_tipo = 'VENTA' and referencia_id = v.id
     ) then
    insert into inventario_movimientos
      (producto_id, usuario_id, tipo, cantidad, costo_unitario, referencia_tipo, referencia_id, observacion, fecha_movimiento)
    select m.producto_id, m.usuario_id, m.tipo, m.cantidad, m.costo_unitario,
           coalesce(m.referencia_tipo, 'VENTA'), v.id, m.observacion, coalesce(m.fecha_movimiento, v_ahora)
    from jsonb_populate_recordset(null::inventario_movimientos, p_movimientos) m
    where exists (select 1 from productos p where p.id = m.producto_id);
  end if;

  -- Crédito
  if p_credito is not null and jsonb_typeof(p_credito) = 'object'
     and not exists (select 1 from creditos_ventas where venta_id = v.id) then
    insert into creditos_ventas
      (venta_id, cliente_id, usuario_id, fecha_credito, fecha_vencimiento, total_credito, saldo_pendiente, estado, observaciones)
    select v.id, c.cliente_id, c.usuario_id, coalesce(c.fecha_credito, v_ahora), c.fecha_vencimiento,
           c.total_credito, coalesce(c.saldo_pendiente, c.total_credito), coalesce(c.estado, 'PENDIENTE'), c.observaciones
    from jsonb_populate_record(null::creditos_ventas, p_credito) c;
  end if;

  return jsonb_build_object('venta', to_jsonb(v), 'creada', v_creada);
end;
$$;

-- Solo el backend (service_role) puede llamarla; nunca desde el navegador con la llave anónima
revoke all on function registrar_venta(jsonb, jsonb, jsonb, jsonb, jsonb) from public, anon, authenticated;
grant execute on function registrar_venta(jsonb, jsonb, jsonb, jsonb, jsonb) to service_role;

-- Para revisar ventas a crédito que quedaron a medias antes de este cambio (venta sin crédito).
-- Al reenviarse desde el POS ahora se completan solas; si ya no están en ninguna cola,
-- estas son las que hay que capturar a mano:
select v.id, v.folio, v.total, v.fecha_venta
from ventas v
where v.observacion like 'Venta registrada a crédito%'
  and not exists (select 1 from creditos_ventas c where c.venta_id = v.id)
order by v.id desc;
