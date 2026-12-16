create table if not exists tipos (
  id bigint generated always as identity primary key,
  nome text unique not null,
  ativo boolean not null default true
);

create table if not exists fila (
  id bigint generated always as identity primary key,
  nome text not null,
  tipo text not null,
  preferencial boolean not null default false,
  origem text not null default 'balcao',          -- 'balcao' ou 'qr'
  status text not null default 'aguardando',      -- aguardando, chamado, atendendo, finalizado, ausente, desistiu
  atendente text,
  criado_em timestamptz not null default now(),
  chamado_em timestamptz,
  inicio_em timestamptz,
  fim_em timestamptz
);

insert into tipos (nome) values
  ('Reserva'), ('Devolução'), ('Financeiro'), ('Multas'),
  ('Problemas no contrato'), ('Problemas mecânicos')
on conflict (nome) do nothing;

alter table tipos enable row level security;
alter table fila enable row level security;

drop policy if exists "acesso_tipos" on tipos;
drop policy if exists "acesso_fila" on fila;
create policy "acesso_tipos" on tipos for all to anon using (true) with check (true);
create policy "acesso_fila" on fila for all to anon using (true) with check (true);
