-- ============================================================
-- Fila de atendimento - banco completo (Supabase/PostgreSQL)
-- Pode rodar este arquivo de novo sem perder dados.
--
-- Perfis:
--   gerente   -> opera a fila, vê Relatório e Ajustes, cadastra colaboradores
--   atendente -> só opera a fila
--   cliente   -> sessão anônima; só insere e lê o próprio registro
--
-- Depois de rodar este arquivo, faça no dashboard do Supabase:
-- 1) Authentication > Sign In / Providers: ligue "Allow anonymous sign-ins"
--    (necessário para o cliente entrar na fila pelo celular).
-- 2) Authentication > Users > Add user: crie a conta do gerente com o e-mail
--    gerente@moover.local (senha à sua escolha) e marque "Auto Confirm User".
--    Assim você entra na tela digitando só o usuário "gerente".
--    (Se criar com outro e-mail, entre digitando o e-mail completo.)
-- 3) Rode o comando abaixo para liberar a conta como gerente:
--    insert into public.atendentes (user_id, usuario, papel)
--    select id, 'gerente', 'gerente' from auth.users
--     where email = 'gerente@moover.local'
--    on conflict (user_id) do update set usuario = excluded.usuario, papel = 'gerente';
--
-- Os colaboradores (atendentes) são cadastrados pelo próprio gerente,
-- na aba "Ajustes" da tela de atendimento. O login deles é o usuário
-- digitado + a senha (o sistema usa usuario@moover.local por baixo).
-- ============================================================

-- ---------- Tabelas ----------
create table if not exists tipos (
  id bigint generated always as identity primary key,
  nome text unique not null,
  ativo boolean not null default true,
  exige_motivo boolean not null default false
);

create table if not exists fila (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete set null,
  nome text not null,
  tipo text not null,
  preferencial boolean not null default false,
  origem text not null default 'balcao',          -- 'balcao' ou 'qr'
  status text not null default 'aguardando',      -- aguardando, chamado, atendendo, finalizado, ausente, desistiu, cancelado
  atendente text,
  criado_em timestamptz not null default now(),
  chamado_em timestamptz,
  inicio_em timestamptz,
  fim_em timestamptz,
  motivo_devolucao text,
  motivo_cancelamento text,
  cancelado_por text
);

create table if not exists config (
  chave text primary key,
  valor text not null
);


-- equipe autorizada (vinculada a usuários do Supabase Auth)
create table if not exists atendentes (
  user_id uuid primary key references auth.users(id) on delete cascade,
  usuario text,
  papel text not null default 'atendente'
    constraint atendentes_papel_check check (papel in ('gerente', 'atendente')),
  criado_em timestamptz not null default now()
);

-- ---------- Atualização de bancos já existentes ----------
-- remove o código rotativo de QR de uma versão anterior (se existir)
drop policy if exists "fila_inserir" on fila;
drop function if exists public.codigo_qr();
drop function if exists public.qr_valido(text);
drop function if exists public.qr_token_do_bucket(bigint, text);
drop table if exists public.fila_segredo;
alter table fila drop column if exists qr_token;

do $$
begin
  if not exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'tipos' and column_name = 'exige_motivo'
  ) then
    alter table tipos add column exige_motivo boolean not null default false;
    update tipos set exige_motivo = true where nome ilike '%devolu%';
  end if;
end $$;

alter table fila add column if not exists user_id uuid references auth.users(id) on delete set null;
alter table fila add column if not exists motivo_devolucao text;
alter table fila add column if not exists motivo_cancelamento text;
alter table fila add column if not exists cancelado_por text;
alter table fila add column if not exists oficina_em timestamptz;

alter table atendentes add column if not exists usuario text;
alter table atendentes add column if not exists papel text not null default 'atendente';
alter table atendentes add column if not exists criado_em timestamptz not null default now();

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'atendentes_papel_check') then
    alter table atendentes add constraint atendentes_papel_check check (papel in ('gerente', 'atendente'));
  end if;
end $$;

update atendentes a
   set usuario = lower(split_part(u.email, '@', 1))
  from auth.users u
 where u.id = a.user_id and a.usuario is null;

create unique index if not exists atendentes_usuario_idx on atendentes (usuario);

-- ---------- Dados iniciais ----------
insert into tipos (nome, exige_motivo) values
  ('Reserva', false), ('Devolução', true), ('Financeiro', false), ('Multas', false),
  ('Problemas no contrato', false), ('Problemas mecânicos', false)
on conflict (nome) do nothing;

insert into config (chave, valor) values
  ('limite_espera', '20'), ('limite_atendimento', '20'), ('loja_raio', '150')
on conflict (chave) do nothing;

create index if not exists fila_criado_em_idx on fila (criado_em);
create index if not exists fila_status_idx on fila (status);

-- ---------- Funções auxiliares ----------
-- true quando o usuário logado é gerente ou atendente
create or replace function public.eh_atendente()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.atendentes where user_id = auth.uid());
$$;

-- true quando o usuário logado é gerente
create or replace function public.eh_gerente()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.atendentes
     where user_id = auth.uid() and papel = 'gerente'
  );
$$;

-- perfil do usuário logado: 'gerente', 'atendente' ou null
create or replace function public.meu_papel()
returns text
language sql stable security definer set search_path = public
as $$
  select papel from public.atendentes where user_id = auth.uid();
$$;

-- posição do próprio cliente na fila (o cliente não pode ler os outros registros)
create or replace function public.minha_posicao(p_id bigint)
returns integer
language plpgsql stable security definer set search_path = public
as $$
declare
  eu fila%rowtype;
begin
  select * into eu from fila
   where id = p_id and (user_id = auth.uid() or public.eh_atendente());
  if not found or eu.status <> 'aguardando' then
    return null;
  end if;
  return 1 + (
    select count(*) from fila f
     where f.status = 'aguardando'
       and (
         f.preferencial > eu.preferencial
         or (f.preferencial = eu.preferencial and f.criado_em < eu.criado_em)
         or (f.preferencial = eu.preferencial and f.criado_em = eu.criado_em and f.id < eu.id)
       )
  );
end $$;

-- cliente só sai enquanto está aguardando (e só do próprio registro)
create or replace function public.sair_da_fila(p_id bigint)
returns boolean
language plpgsql security definer set search_path = public
as $$
begin
  update fila
     set status = 'desistiu', fim_em = now()
   where id = p_id
     and user_id = auth.uid()
     and status = 'aguardando';
  return found;
end $$;

-- ---------- Restrição por localização (QR fixo na loja) ----------
-- Distância em metros entre dois pontos (fórmula de Haversine).
create or replace function public.distancia_metros(p_lat1 double precision, p_lng1 double precision, p_lat2 double precision, p_lng2 double precision)
returns double precision
language sql immutable
as $$
  select case when p_lat1 is null or p_lng1 is null or p_lat2 is null or p_lng2 is null then null
    else 6371000 * 2 * asin(sqrt(
      power(sin(radians(p_lat2 - p_lat1) / 2), 2) +
      cos(radians(p_lat1)) * cos(radians(p_lat2)) *
      power(sin(radians(p_lng2 - p_lng1) / 2), 2)
    )) end;
$$;

-- Entrada do cliente pelo QR code: só aceita se a localização informada
-- pelo celular estiver dentro do raio da loja (config: loja_lat, loja_lng, loja_raio).
-- A localização do cliente não é guardada.
create or replace function public.entrar_na_fila(p_nome text, p_tipo text, p_lat double precision, p_lng double precision)
returns bigint
language plpgsql security definer set search_path = public
as $$
declare
  v_nome text := trim(coalesce(p_nome, ''));
  v_lat text;
  v_lng text;
  v_raio double precision;
  v_dist double precision;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'Sessão inválida. Recarregue a página.';
  end if;
  if length(v_nome) < 1 or length(v_nome) > 60 then
    raise exception 'Digite seu nome.';
  end if;
  if not exists (select 1 from public.tipos t where t.nome = p_tipo and t.ativo) then
    raise exception 'Tipo de atendimento indisponível.';
  end if;
  select valor into v_lat from public.config where chave = 'loja_lat';
  select valor into v_lng from public.config where chave = 'loja_lng';
  select coalesce(nullif(valor, '')::double precision, 150) into v_raio from public.config where chave = 'loja_raio';
  if v_lat is null or v_lng is null or v_lat = '' or v_lng = '' then
    raise exception 'A loja ainda não configurou a localização. Avise o atendente.';
  end if;
  v_dist := public.distancia_metros(v_lat::double precision, v_lng::double precision, p_lat, p_lng);
  if v_dist is null or v_dist > coalesce(v_raio, 150) then
    raise exception 'Você precisa estar na loja para entrar na fila.';
  end if;
  insert into public.fila (user_id, nome, tipo, preferencial, origem, status)
  values (auth.uid(), v_nome, p_tipo, false, 'qr', 'aguardando')
  returning id into v_id;
  return v_id;
end $$;

-- lista a equipe (só o gerente recebe dados)
create or replace function public.listar_equipe()
returns table (usuario text, papel text, criado_em timestamptz)
language sql stable security definer set search_path = public
as $$
  select a.usuario, a.papel, a.criado_em
    from public.atendentes a
   where public.eh_gerente()
   order by a.papel, a.usuario;
$$;

-- o gerente cadastra um colaborador (usuário + senha) com perfil atendente.
-- O login é convertido para usuario@moover.local no Supabase Auth.
create or replace function public.cadastrar_colaborador(p_usuario text, p_senha text)
returns text
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_usuario text := lower(trim(coalesce(p_usuario, '')));
  v_email text;
  v_id uuid := gen_random_uuid();
begin
  if not public.eh_gerente() then
    raise exception 'Apenas o gerente pode cadastrar colaboradores.';
  end if;
  if v_usuario !~ '^[a-z0-9][a-z0-9._-]{2,29}$' then
    raise exception 'Usuário inválido. Use de 3 a 30 caracteres: letras sem acento, números, ponto, hífen ou sublinhado.';
  end if;
  if length(coalesce(p_senha, '')) < 6 or length(p_senha) > 72 then
    raise exception 'A senha precisa ter de 6 a 72 caracteres.';
  end if;
  v_email := v_usuario || '@moover.local';
  if exists (select 1 from auth.users where lower(email) = v_email)
     or exists (select 1 from public.atendentes where usuario = v_usuario) then
    raise exception 'Este usuário já existe.';
  end if;

  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change
  ) values (
    '00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated',
    v_email, extensions.crypt(p_senha, extensions.gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(),
    '', '', '', ''
  );

  insert into auth.identities (
    id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at
  ) values (
    gen_random_uuid(), v_id, v_id::text,
    jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true),
    'email', now(), now(), now()
  );

  insert into public.atendentes (user_id, usuario, papel) values (v_id, v_usuario, 'atendente');
  return v_usuario;
end $$;

-- remove a função antiga (substituída por meu_papel)
drop function if exists public.sou_atendente();

-- ---------- Permissões e RLS ----------
alter table tipos enable row level security;
alter table fila enable row level security;
alter table config enable row level security;
alter table atendentes enable row level security;

-- remove as políticas antigas (inclusive as abertas do setup original)
drop policy if exists "acesso_tipos" on tipos;
drop policy if exists "acesso_fila" on fila;
drop policy if exists "tipos_leitura" on tipos;
drop policy if exists "tipos_inserir" on tipos;
drop policy if exists "tipos_alterar" on tipos;
drop policy if exists "tipos_apagar" on tipos;
drop policy if exists "fila_leitura" on fila;
drop policy if exists "fila_inserir" on fila;
drop policy if exists "fila_alterar" on fila;
drop policy if exists "config_leitura" on config;
drop policy if exists "config_inserir" on config;
drop policy if exists "config_alterar" on config;
drop policy if exists "config_apagar" on config;

-- tipos: todo usuário logado lê; só o gerente altera
create policy "tipos_leitura" on tipos for select to authenticated using (true);
create policy "tipos_inserir" on tipos for insert to authenticated with check (public.eh_gerente());
create policy "tipos_alterar" on tipos for update to authenticated using (public.eh_gerente()) with check (public.eh_gerente());
create policy "tipos_apagar" on tipos for delete to authenticated using (public.eh_gerente());

-- fila:
--   gerente lê tudo (relatórios);
--   atendente lê só os registros recentes (fila do dia);
--   cliente lê só o próprio registro.
create policy "fila_leitura" on fila for select to authenticated
using (
  public.eh_gerente()
  or (public.eh_atendente() and criado_em >= now() - interval '36 hours')
  or (public.eh_atendente() and status in ('oficina_orcamento', 'oficina_aprovado'))
  or user_id = auth.uid()
);

-- só a equipe (atendente ou gerente) insere direto na tabela (balcão).
-- O cliente entra apenas pela função entrar_na_fila, que confere a localização.
create policy "fila_inserir" on fila for insert to authenticated
with check (public.eh_atendente());

-- só equipe (atendente ou gerente) altera a fila
create policy "fila_alterar" on fila for update to authenticated
using (public.eh_atendente()) with check (public.eh_atendente());
-- sem política de delete: ninguém apaga registros pelo aplicativo

-- config: equipe lê os prazos; só o gerente altera
create policy "config_leitura" on config for select to authenticated using (public.eh_atendente());
create policy "config_inserir" on config for insert to authenticated with check (public.eh_gerente());
create policy "config_alterar" on config for update to authenticated using (public.eh_gerente()) with check (public.eh_gerente());
create policy "config_apagar" on config for delete to authenticated using (public.eh_gerente());

-- atendentes: sem política (ninguém lê ou altera direto; só pelas funções)

-- ---------- Grants ----------
revoke all on tipos, fila, config, atendentes from anon;
revoke all on all sequences in schema public from anon;
revoke all on atendentes from authenticated;

grant select, insert, update, delete on tipos, fila, config to authenticated;
grant usage, select on all sequences in schema public to authenticated;

revoke execute on function public.eh_atendente() from public, anon;
revoke execute on function public.eh_gerente() from public, anon;
revoke execute on function public.meu_papel() from public, anon;
revoke execute on function public.minha_posicao(bigint) from public, anon;
revoke execute on function public.sair_da_fila(bigint) from public, anon;
revoke execute on function public.listar_equipe() from public, anon;
revoke execute on function public.cadastrar_colaborador(text, text) from public, anon;
revoke execute on function public.distancia_metros(double precision, double precision, double precision, double precision) from public, anon;
revoke execute on function public.entrar_na_fila(text, text, double precision, double precision) from public, anon;

grant execute on function public.eh_atendente() to authenticated;
grant execute on function public.eh_gerente() to authenticated;
grant execute on function public.meu_papel() to authenticated;
grant execute on function public.minha_posicao(bigint) to authenticated;
grant execute on function public.sair_da_fila(bigint) to authenticated;
grant execute on function public.listar_equipe() to authenticated;
grant execute on function public.cadastrar_colaborador(text, text) to authenticated;
grant execute on function public.entrar_na_fila(text, text, double precision, double precision) to authenticated;
