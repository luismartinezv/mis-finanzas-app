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
  estado text not null default 'pendiente' check (estado in ('pendiente','hecho','descartado'))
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

-- la llama el atajo del iPhone, sin sesión: el código dice de quién es el pago
create function public.pago_nuevo(codigo text, comercio text, importe text, tarjeta text default '') returns boolean
language plpgsql security definer set search_path = '' as $$
declare u uuid;
begin
  select c.user_id into u from privado.codigos c where c.huella = encode(sha256(convert_to(coalesce(pago_nuevo.codigo, ''), 'UTF8')), 'hex');
  if u is null then raise exception 'codigo no valido' using errcode = '42501'; end if;
  if (select count(*) from public.pagos p where p.user_id = u and p.recibido > now() - interval '1 day') >= 200 then
    raise exception 'demasiados pagos' using errcode = '54000';
  end if;
  insert into public.pagos (user_id, comercio, importe, tarjeta)
  values (u, left(coalesce(pago_nuevo.comercio, ''), 120), left(coalesce(pago_nuevo.importe, ''), 40), left(coalesce(pago_nuevo.tarjeta, ''), 80));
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
