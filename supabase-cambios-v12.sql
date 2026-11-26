-- =====================================================
-- TULI · Cambios v12: EDITAR Y ELIMINAR TANDAS, VENTAS, MOVIMIENTOS Y CIERRES
-- Ejecutar DESPUÉS de supabase-cambios-v11.sql (SQL Editor → Run).
-- Es seguro ejecutarlo más de una vez.
--
-- Qué hace:
--  1) Permite editar y eliminar tandas (ajustando inventario de prendas y empaques,
--     y limpiando los movimientos de caja correspondientes).
--  2) Permite eliminar archivos Excel de tandas en Storage (bucket "tandas") para
--     no ocupar espacio en Supabase.
--  3) Permite eliminar movimientos de caja individuales, ventas (devolviendo el
--     stock al inventario) y cierres de mes guardados.
-- =====================================================

-- ---------- 1) Permisos de Storage para el bucket "tandas" ----------
drop policy if exists "tandas_actualizar" on storage.objects;
drop policy if exists "tandas_borrar"     on storage.objects;
create policy "tandas_actualizar" on storage.objects for update to authenticated using (bucket_id = 'tandas');
create policy "tandas_borrar"     on storage.objects for delete to authenticated using (bucket_id = 'tandas');

-- ---------- 2) Permisos de eliminación directa (RLS) ----------
drop policy if exists "lotes_editar"       on public.lotes;
drop policy if exists "lotes_borrar"       on public.lotes;
drop policy if exists "movimientos_borrar" on public.movimientos;
drop policy if exists "ventas_borrar"      on public.ventas;
drop policy if exists "cierres_borrar"     on public.cierres;
drop policy if exists "actividad_borrar"   on public.actividad;

create policy "lotes_editar"       on public.lotes       for update to authenticated using (true) with check (true);
create policy "lotes_borrar"       on public.lotes       for delete to authenticated using (true);
create policy "movimientos_borrar" on public.movimientos for delete to authenticated using (true);
create policy "ventas_borrar"      on public.ventas      for delete to authenticated using (true);
create policy "cierres_borrar"     on public.cierres     for delete to authenticated using (true);
create policy "actividad_borrar"   on public.actividad   for delete to authenticated using (true);

-- ---------- 3) ELIMINAR TANDA (revierte stock, empaques y movimientos de caja) ----------
create or replace function public.eliminar_lote(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_usuaria text := public.usuaria_actual();
  v_lote    public.lotes%rowtype;
  v_item    jsonb;
  v_emp     jsonb;
  v_prod    public.productos%rowtype;
  v_idx     int;
  v_stock   int;
  v_cant    int;
begin
  select * into v_lote from public.lotes where id = p_id for update;
  if not found then
    raise exception 'La tanda ya no existe';
  end if;

  -- Revertir stock de prendas
  for v_item in select * from jsonb_array_elements(coalesce(v_lote.items, '[]'::jsonb)) loop
    v_cant := coalesce((v_item->>'cantidad')::int, 0);
    if v_cant <= 0 then continue; end if;

    select * into v_prod from public.productos
     where id = (v_item->>'producto_id')::uuid for update;
    if not found then continue; end if;

    v_idx := null;
    for i in 0 .. coalesce(jsonb_array_length(v_prod.variantes), 0) - 1 loop
      if v_prod.variantes->i->>'talla' = v_item->>'talla'
         and v_prod.variantes->i->>'color' = v_item->>'color' then
        v_idx := i; exit;
      end if;
    end loop;

    if v_idx is not null then
      v_stock := greatest(0, coalesce((v_prod.variantes->v_idx->>'stock')::int, 0) - v_cant);
      v_prod.variantes := jsonb_set(v_prod.variantes, array[v_idx::text, 'stock'], to_jsonb(v_stock));
      update public.productos set variantes = v_prod.variantes, actualizado_en = now() where id = v_prod.id;
    end if;
  end loop;

  -- Revertir stock de empaques
  for v_emp in select * from jsonb_array_elements(coalesce(v_lote.empaques, '[]'::jsonb)) loop
    v_cant := coalesce((v_emp->>'cantidad')::int, 0);
    if v_cant <= 0 then continue; end if;
    update public.empaques
       set cantidad = greatest(0, cantidad - v_cant)
     where id = v_emp->>'id';
  end loop;

  -- Eliminar movimientos de caja asociados a esta tanda
  delete from public.movimientos
   where concepto in (
     'Prendas · '  || v_lote.nombre,
     'Envío · '    || v_lote.nombre,
     'Empaques · ' || v_lote.nombre
   )
   or (v_lote.numero is not null and (
     concepto like 'Prendas · Tanda '  || v_lote.numero || '%'
     or concepto like 'Envío · Tanda '    || v_lote.numero || '%'
     or concepto like 'Empaques · Tanda ' || v_lote.numero || '%'
   ));

  delete from public.lotes where id = p_id;

  insert into public.actividad (usuaria, texto)
  values (v_usuaria, 'eliminó ' || v_lote.nombre);
end $$;

-- ---------- 4) EDITAR TANDA (revierte lo anterior y aplica los nuevos datos) ----------
create or replace function public.editar_lote(p_id uuid, p_descripcion text, p_envio numeric, p_items jsonb, p_empaques jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_usuaria  text := public.usuaria_actual();
  v_lote     public.lotes%rowtype;
  v_desc     text := left(trim(coalesce(p_descripcion, '')), 60);
  v_nombre   text;
  v_envio    numeric := coalesce(p_envio, 0);
  v_item     jsonb;
  v_emp      jsonb;
  v_prod     public.productos%rowtype;
  v_idx      int;
  v_stock    int;
  v_cant     int;
  v_costo    numeric;
  v_cant_e   int;
  v_costo_e  numeric;
  v_nom_e    text;
  v_tot_pren numeric := 0;
  v_tot_emp  numeric := 0;
  v_lineas   jsonb := '[]'::jsonb;
  v_empl     jsonb := '[]'::jsonb;
begin
  if v_envio < 0 then raise exception 'El envío no puede ser negativo'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'La tanda no tiene prendas';
  end if;

  select * into v_lote from public.lotes where id = p_id for update;
  if not found then
    raise exception 'La tanda ya no existe';
  end if;

  -- 1) Revertir stock anterior de prendas
  for v_item in select * from jsonb_array_elements(coalesce(v_lote.items, '[]'::jsonb)) loop
    v_cant := coalesce((v_item->>'cantidad')::int, 0);
    if v_cant <= 0 then continue; end if;

    select * into v_prod from public.productos
     where id = (v_item->>'producto_id')::uuid for update;
    if not found then continue; end if;

    v_idx := null;
    for i in 0 .. coalesce(jsonb_array_length(v_prod.variantes), 0) - 1 loop
      if v_prod.variantes->i->>'talla' = v_item->>'talla'
         and v_prod.variantes->i->>'color' = v_item->>'color' then
        v_idx := i; exit;
      end if;
    end loop;

    if v_idx is not null then
      v_stock := greatest(0, coalesce((v_prod.variantes->v_idx->>'stock')::int, 0) - v_cant);
      v_prod.variantes := jsonb_set(v_prod.variantes, array[v_idx::text, 'stock'], to_jsonb(v_stock));
      update public.productos set variantes = v_prod.variantes, actualizado_en = now() where id = v_prod.id;
    end if;
  end loop;

  -- 2) Revertir stock anterior de empaques
  for v_emp in select * from jsonb_array_elements(coalesce(v_lote.empaques, '[]'::jsonb)) loop
    v_cant := coalesce((v_emp->>'cantidad')::int, 0);
    if v_cant <= 0 then continue; end if;
    update public.empaques
       set cantidad = greatest(0, cantidad - v_cant)
     where id = v_emp->>'id';
  end loop;

  -- 3) Aplicar nuevas prendas y costos
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_cant  := (v_item->>'cantidad')::int;
    v_costo := (v_item->>'costo_unit')::numeric;
    if v_cant is null or v_cant <= 0 then raise exception 'Cantidad inválida'; end if;
    if v_costo is null or v_costo < 0 then raise exception 'Costo inválido'; end if;

    select * into v_prod from public.productos
     where id = (v_item->>'producto_id')::uuid for update;
    if not found then raise exception 'Una prenda ya no existe'; end if;

    v_idx := null;
    for i in 0 .. coalesce(jsonb_array_length(v_prod.variantes), 0) - 1 loop
      if v_prod.variantes->i->>'talla' = v_item->>'talla'
         and v_prod.variantes->i->>'color' = v_item->>'color' then
        v_idx := i; exit;
      end if;
    end loop;

    if v_idx is null then
      v_prod.variantes := v_prod.variantes || jsonb_build_object(
        'talla', v_item->>'talla', 'color', v_item->>'color', 'stock', v_cant);
    else
      v_prod.variantes := jsonb_set(v_prod.variantes, array[v_idx::text, 'stock'],
        to_jsonb(coalesce((v_prod.variantes->v_idx->>'stock')::int, 0) + v_cant));
    end if;

    update public.productos
       set variantes = v_prod.variantes, costo = v_costo, actualizado_en = now()
     where id = v_prod.id;

    v_tot_pren := v_tot_pren + v_cant * v_costo;
    v_lineas := v_lineas || jsonb_build_object(
      'producto_id', v_prod.id, 'nombre', v_prod.nombre,
      'talla', v_item->>'talla', 'color', v_item->>'color',
      'cantidad', v_cant, 'costo_unit', v_costo);
  end loop;

  -- 4) Aplicar nuevos empaques
  for v_emp in select * from jsonb_array_elements(coalesce(p_empaques, '[]'::jsonb)) loop
    v_cant_e  := (v_emp->>'cantidad')::int;
    v_costo_e := (v_emp->>'costo_unit')::numeric;
    if v_cant_e is null or v_cant_e <= 0 then continue; end if;

    update public.empaques
       set cantidad = cantidad + v_cant_e, costo_unit = v_costo_e
     where id = v_emp->>'id'
     returning nombre into v_nom_e;
    if not found then raise exception 'Empaque no válido'; end if;

    v_tot_emp := v_tot_emp + v_cant_e * v_costo_e;
    v_empl := v_empl || jsonb_build_object(
      'id', v_emp->>'id', 'nombre', v_nom_e, 'cantidad', v_cant_e, 'costo_unit', v_costo_e);
  end loop;

  v_nombre := 'Tanda ' || v_lote.numero || case when v_desc <> '' then ' · ' || v_desc else '' end;

  -- 5) Reemplazar movimientos de caja asociados a la tanda
  delete from public.movimientos
   where concepto in (
     'Prendas · '  || v_lote.nombre,
     'Envío · '    || v_lote.nombre,
     'Empaques · ' || v_lote.nombre
   )
   or (v_lote.numero is not null and (
     concepto like 'Prendas · Tanda '  || v_lote.numero || '%'
     or concepto like 'Envío · Tanda '    || v_lote.numero || '%'
     or concepto like 'Empaques · Tanda ' || v_lote.numero || '%'
   ));

  if v_tot_pren > 0 then
    insert into public.movimientos (usuaria, tipo, concepto, monto, creado_en)
    values (v_usuaria, 'mercancia', 'Prendas · ' || v_nombre, round(v_tot_pren, 2), v_lote.creado_en);
  end if;
  if v_envio > 0 then
    insert into public.movimientos (usuaria, tipo, concepto, monto, creado_en)
    values (v_usuaria, 'gasto', 'Envío · ' || v_nombre, round(v_envio, 2), v_lote.creado_en);
  end if;
  if v_tot_emp > 0 then
    insert into public.movimientos (usuaria, tipo, concepto, monto, creado_en)
    values (v_usuaria, 'gasto', 'Empaques · ' || v_nombre, round(v_tot_emp, 2), v_lote.creado_en);
  end if;

  update public.lotes
     set nombre      = v_nombre,
         descripcion = v_desc,
         costo_envio = v_envio,
         items       = v_lineas,
         empaques    = v_empl,
         total       = v_tot_pren + v_envio + v_tot_emp
   where id = p_id;

  insert into public.actividad (usuaria, texto)
  values (v_usuaria, 'editó ' || v_nombre || ' ($' || to_char(v_tot_pren + v_envio + v_tot_emp, 'FM999990.00') || ')');

  return jsonb_build_object('id', p_id, 'numero', v_lote.numero, 'nombre', v_nombre);
end $$;

-- ---------- 5) ELIMINAR VENTA (devuelve las prendas y empaques al inventario) ----------
create or replace function public.eliminar_venta(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_usuaria text := public.usuaria_actual();
  v_venta   public.ventas%rowtype;
  v_item    jsonb;
  v_prod    public.productos%rowtype;
  v_idx     int;
  v_cant    int;
begin
  select * into v_venta from public.ventas where id = p_id for update;
  if not found then
    raise exception 'La venta ya no existe';
  end if;

  for v_item in select * from jsonb_array_elements(coalesce(v_venta.items, '[]'::jsonb)) loop
    v_cant := coalesce((v_item->>'cantidad')::int, 0);
    if v_cant <= 0 then continue; end if;

    select * into v_prod from public.productos
     where id = (v_item->>'producto_id')::uuid for update;
    if not found then continue; end if;

    v_idx := null;
    for i in 0 .. coalesce(jsonb_array_length(v_prod.variantes), 0) - 1 loop
      if v_prod.variantes->i->>'talla' = v_item->>'talla'
         and v_prod.variantes->i->>'color' = v_item->>'color' then
        v_idx := i; exit;
      end if;
    end loop;

    if v_idx is not null then
      v_prod.variantes := jsonb_set(v_prod.variantes, array[v_idx::text, 'stock'],
        to_jsonb(coalesce((v_prod.variantes->v_idx->>'stock')::int, 0) + v_cant));
      update public.productos set variantes = v_prod.variantes, actualizado_en = now() where id = v_prod.id;
    end if;
  end loop;

  if v_venta.bolsa is not null then
    update public.empaques set cantidad = cantidad + 1 where id = v_venta.bolsa;
  end if;
  if coalesce(v_venta.etiquetas, 0) > 0 then
    update public.empaques set cantidad = cantidad + v_venta.etiquetas where id = 'etiqueta';
  end if;

  delete from public.ventas where id = p_id;

  insert into public.actividad (usuaria, texto)
  values (v_usuaria, 'eliminó una venta de $' || to_char(v_venta.total, 'FM999990.00'));
end $$;

-- ---------- 6) Permisos ----------
revoke execute on function public.eliminar_lote(uuid) from public, anon;
revoke execute on function public.editar_lote(uuid, text, numeric, jsonb, jsonb) from public, anon;
revoke execute on function public.eliminar_venta(uuid) from public, anon;

grant execute on function public.eliminar_lote(uuid) to authenticated;
grant execute on function public.editar_lote(uuid, text, numeric, jsonb, jsonb) to authenticated;
grant execute on function public.eliminar_venta(uuid) to authenticated;
