-- Mis finanzas: base de datos para una sola persona.
-- La app solo puede leer sus filas; toda escritura pasa por guardar().
create schema if not exists privado;
revoke all on schema privado from public, anon, authenticated;
create sequence if not exists privado.docs_seq;

create table public.docs (
  user_id uuid not null references auth.users(id) on delete cascade,
  col text not null check (col in ('movimientos','config','metas','cuadres','cambios')),
  id text not null check (id ~ '^[A-Za-z0-9_-]{1,80}$'),
  data jsonb not null check (jsonb_typeof(data) = 'object' and length(data::text) < 60000),
  borrado boolean not null default false,
  seq bigint not null default 0,
  actualizado timestamptz not null default now(),
  primary key (user_id, col, id)
);
create index docs_seq_idx on public.docs (user_id, seq);

create table public.pagos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  comercio text not null,
  importe text not null,
  tarjeta text not null default '',
  recibido timestamptz not null default now(),
  estado text not null default 'pendiente' check (estado in ('pendiente','hecho','descartado')),
  tipo text not null default 'gasto' check (tipo in ('gasto','ingreso')),
  origen text not null default 'wallet' check (origen in ('wallet','aviso','propio')),
  texto text not null default '',
  par boolean not null default false
);
create index pagos_idx on public.pagos (user_id, estado, recibido);

-- del código del atajo solo se guarda la huella
create table privado.codigos (
  user_id uuid primary key references auth.users(id) on delete cascade,
  huella text not null unique,
  creado timestamptz not null default now()
);
create table privado.historial (
  n bigint generated always as identity primary key,
  cuando timestamptz not null default now(),
  user_id uuid not null, col text not null, id text not null, data jsonb not null, borrado boolean not null
);
create table privado.latido (uno boolean primary key default true check (uno), cuando timestamptz not null default now());

create function privado.sella() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then
    insert into privado.historial (user_id, col, id, data, borrado) values (old.user_id, old.col, old.id, old.data, old.borrado);
  end if;
  new.seq := nextval('privado.docs_seq');
  new.actualizado := now();
  return new;
end $$;
create trigger docs_sella before insert or update on public.docs for each row execute function privado.sella();

create function privado.fusiona(a jsonb, b jsonb) returns jsonb language plpgsql immutable set search_path = '' as $$
declare k text; r jsonb;
begin
  if a is null or jsonb_typeof(a) <> 'object' or jsonb_typeof(b) <> 'object' then return b; end if;
  r := a;
  for k in select jsonb_object_keys(b) loop
    r := jsonb_set(r, array[k], privado.fusiona(a -> k, b -> k), true);
  end loop;
  return r;
end $$;

create function public.guardar(ops jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid(); o jsonb;
begin
  if u is null then raise exception 'sin sesion' using errcode = '42501'; end if;
  if jsonb_typeof(ops) <> 'array' or jsonb_array_length(ops) > 500 then raise exception 'lote no valido' using errcode = '22023'; end if;
  -- un guardado detrás de otro: así el orden de seq es el orden real
  perform pg_advisory_xact_lock(hashtext(u::text));
  for o in select value from jsonb_array_elements(ops) loop
    if o ->> 'op' = 'set' then
      insert into public.docs as d (user_id, col, id, data) values (u, o ->> 'col', o ->> 'id', o -> 'data')
      on conflict (user_id, col, id) do update set data = excluded.data, borrado = false;
    elsif o ->> 'op' = 'merge' then
      insert into public.docs as d (user_id, col, id, data) values (u, o ->> 'col', o ->> 'id', o -> 'data')
      on conflict (user_id, col, id) do update
        set data = case when d.borrado then excluded.data else privado.fusiona(d.data, excluded.data) end, borrado = false;
    elsif o ->> 'op' = 'borrar' then
      update public.docs d set borrado = true where d.user_id = u and d.col = o ->> 'col' and d.id = o ->> 'id' and not d.borrado;
    elsif o ->> 'op' = 'pago' then
      update public.pagos p set estado = o ->> 'data' where p.user_id = u and p.id = (o ->> 'id')::uuid;
    else
      raise exception 'operacion desconocida' using errcode = '22023';
    end if;
  end loop;
end $$;

create function public.codigo_pon(p_codigo text) returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'sin sesion' using errcode = '42501'; end if;
  if p_codigo is null or length(p_codigo) < 24 then raise exception 'codigo corto' using errcode = '22023'; end if;
  insert into privado.codigos as c (user_id, huella) values (auth.uid(), encode(sha256(convert_to(p_codigo, 'UTF8')), 'hex'))
  on conflict (user_id) do update set huella = excluded.huella, creado = now();
end $$;

create function privado.centimos(t text) returns bigint language plpgsql immutable set search_path = '' as $$
declare s text := btrim(regexp_replace(left(coalesce(t, ''), 40), '[^0-9.,]', '', 'g'), '.,'); m text[];
begin
  if s !~ '[0-9]' then return null; end if;
  m := regexp_match(s, '^(.*)[.,]([0-9]{1,2})$');
  if m is null then return least(regexp_replace(s, '[.,]', '', 'g')::numeric * 100, 1e12)::bigint; end if;
  return least(coalesce(nullif(regexp_replace(m[1], '[.,]', '', 'g'), ''), '0')::numeric * 100 + rpad(m[2], 2, '0')::int, 1e12)::bigint;
end $$;
create function privado.llano(t text) returns text language sql immutable set search_path = '' as $$
  select translate(lower(translate(coalesce(t, ''), chr(160) || chr(8239), '  ')), 'áéíóúüñ', 'aeiouun');
$$;

-- la llama el atajo del iPhone, sin sesión: el código dice de quién es el pago.
-- Con Wallet llegan comercio, importe y tarjeta. Con una notificación del banco llegan su título y su texto.
create function public.pago_nuevo(codigo text, comercio text, importe text, tarjeta text default '') returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  u uuid; cfg jsonb; otro public.pagos; propio boolean := false;
  com text := btrim(left(coalesce(pago_nuevo.comercio, ''), 200));
  imp text := btrim(left(translate(coalesce(pago_nuevo.importe, ''), chr(160) || chr(8239), '  '), 500));
  tar text := left(coalesce(pago_nuevo.tarjeta, ''), 80);
  que text := 'gasto'; ori text := 'wallet'; crudo text := ''; todo text; ll text; cent bigint;
begin
  select c.user_id into u from privado.codigos c where c.huella = encode(sha256(convert_to(coalesce(pago_nuevo.codigo, ''), 'UTF8')), 'hex');
  if u is null then raise exception 'codigo no valido' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('pagos' || u::text));
  if (select count(*) from public.pagos p where p.user_id = u and p.recibido > now() - interval '1 day') >= 200 then
    raise exception 'demasiados pagos' using errcode = '54000';
  end if;
  select d.data into cfg from public.docs d where d.user_id = u and d.col = 'config' and d.id = 'general' and not d.borrado;

  if imp ~ '[[:alpha:]]{4,}' then
    ori := 'aviso'; todo := translate(com, chr(160) || chr(8239), '  ') || E'\n' || imp; ll := privado.llano(todo);
    tar := case when ll ~ 'imagin|nuevo (gasto|ingreso|movimiento) en tu cuenta' then 'imagin' else 'Revolut' end;
    if ll ~ 'has (gastado|pagado|enviado|transferido)|nuevo gasto|(te ha|hemos|se ha) cobrado' then que := 'gasto';
    elsif ll ~ 'has recibido|te ha (enviado|devuelto)|reembols|devolucion|nuevo ingreso' then que := 'ingreso';
    elsif ll ~ 'codigo|autoriz|confirma|verifica|aprueba|rechaza|denega|fallid|insuficiente|no se ha podido|no hemos podido|invita|gana |consigue|oferta|descuento|promo|sorteo'
      then return false;
    else crudo := left(todo, 300); end if;
    imp := coalesce(substring(todo from '((?:[0-9]{1,3}(?:\.[0-9]{3})+|[0-9]+)(?:,[0-9]{1,2})? ?€)'),
      case when crudo = '' then substring(todo from '(?:gastado|pagado|enviado|recibido|cobrado) ([^0-9\s]{0,3} ?[0-9][0-9.,]* ?[^0-9\s]{0,3})') end, '');
    if imp = '' and (crudo <> '' or tar <> 'imagin') then return false; end if;
    if que = 'ingreso' then
      com := coalesce(substring(todo from '\n(.{2,80}?) te ha (?:enviado|devuelto)'), com);
      propio := exists (select 1 from jsonb_array_elements_text(coalesce(cfg -> 'propios', '[]')) x where length(x) > 5 and position(privado.llano(x) in ll) > 0);
    end if;
    if imp = '' then com := case que when 'ingreso' then 'Ingreso en imagin' else 'Gasto en imagin' end; end if;
  end if;
  imp := left(imp, 40); cent := privado.centimos(imp);

  -- la misma compra puede llegar por Wallet y por el banco: vale el primero que traiga el importe
  select p.* into otro from public.pagos p
  where p.user_id = u and not p.par and p.recibido > now() - interval '3 minutes' and (
    (cent is not null and p.origen <> ori and p.tipo = que and privado.centimos(p.importe) = cent)
    or (ori = 'aviso' and tar = 'imagin' and cent is null and que = 'gasto'
        and (p.origen = 'propio' or (p.origen = 'wallet' and lower(cfg -> 'tarjetas' ->> p.tarjeta) = 'imagin')))
    or (p.origen = 'aviso' and p.tarjeta = 'imagin' and p.importe = '' and p.tipo = 'gasto' and p.estado = 'pendiente'
        and (propio or (ori = 'wallet' and lower(cfg -> 'tarjetas' ->> tar) = 'imagin'))))
  order by p.recibido desc limit 1;
  if otro.id is not null then
    if otro.importe = '' then update public.pagos p set par = true, estado = 'descartado' where p.id = otro.id;
    else update public.pagos p set par = true where p.id = otro.id; return true; end if;
  end if;
  insert into public.pagos (user_id, comercio, importe, tarjeta, tipo, origen, texto, par, estado)
  values (u, left(com, 120), imp, tar, que, case when propio then 'propio' else ori end, crudo, otro.id is not null,
    case when propio then 'descartado' else 'pendiente' end);
  return true;
end $$;

create function public.latido() returns timestamptz language sql security definer set search_path = '' as $$
  insert into privado.latido (uno, cuando) values (true, now()) on conflict (uno) do update set cuando = now() returning cuando;
$$;

-- una sola cuenta
create function privado.una_cuenta() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from auth.users) then raise exception 'registro cerrado' using errcode = '42501'; end if;
  return new;
end $$;
create trigger una_cuenta before insert on auth.users for each row execute function privado.una_cuenta();

alter table public.docs enable row level security;
alter table public.pagos enable row level security;
alter table privado.codigos enable row level security;
alter table privado.historial enable row level security;
alter table privado.latido enable row level security;
create policy docs_leer on public.docs for select to authenticated using (user_id = (select auth.uid()));
create policy pagos_leer on public.pagos for select to authenticated using (user_id = (select auth.uid()));

revoke all on public.docs, public.pagos from public, anon, authenticated;
grant select on public.docs, public.pagos to authenticated;
revoke all on function public.guardar(jsonb), public.codigo_pon(text), public.pago_nuevo(text, text, text, text), public.latido() from public, anon, authenticated;
revoke all on all functions in schema privado from public, anon, authenticated;
grant execute on function public.guardar(jsonb), public.codigo_pon(text) to authenticated;
grant execute on function public.pago_nuevo(text, text, text, text), public.latido() to anon, authenticated;

alter publication supabase_realtime add table public.docs, public.pagos;
