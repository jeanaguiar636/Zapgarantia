-- ============================================================================
-- ZapGarantia — Onda 2: audit log do admin + histórico seguro de pagamentos
-- Migração PREPARADA em 22/12/2026. NÃO aplicar sem os pré-requisitos abaixo.
--
-- PRÉ-REQUISITOS:
--   a) SQL 06 (Onda 1) já aplicado (confirmado por Jean em 22/12/2026).
--   b) Backup do banco antes de rodar.
--   c) Conferir que public.payments existe com user_id/status/amount/created_at
--      e que public.is_admin() e public.admin_only() existem (04-admin.sql).
--
-- O que faz:
--   1. Tabela admin_audit_log (só admin lê; ninguém altera/apaga pelo app).
--   2. Função log_admin_action(acao, alvo, detalhe) para o front/admin RPCs
--      registrarem ações sensíveis (mudar plano, bloquear, excluir etc.).
--   3. RPC my_payments(): histórico de pagamentos do próprio usuário
--      (o front já lê a tabela com RLS payments_select_own; esta RPC é a
--      via oficial e devolve só colunas seguras, sem mp_payment_id).
--   4. RPC admin_funnel(): funil cadastro -> criou termo -> assinado ->
--      pagante + receita 30 dias/total, calculado no servidor.
--
-- Testes depois de aplicar:
--   - logado como profissional: select * from public.my_payments();
--     (só os próprios pagamentos)
--   - logado como admin: select public.admin_funnel();
--   - logado como não-admin: admin_funnel deve dar NAO_AUTORIZADO;
--   - select public.log_admin_action('teste', null, '{}'::jsonb) como admin
--     grava 1 linha; como não-admin, erro.
-- ============================================================================

begin;

-- 1) Audit log ---------------------------------------------------------------
create table if not exists public.admin_audit_log (
  id bigint generated always as identity primary key,
  admin_id uuid not null,
  action text not null,
  target_user uuid,
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table public.admin_audit_log enable row level security;
drop policy if exists "audit_select_admin" on public.admin_audit_log;
create policy "audit_select_admin" on public.admin_audit_log
  for select using (public.is_admin());
-- sem policies de insert/update/delete: escrita só pela função abaixo

create or replace function public.log_admin_action(p_action text, p_target uuid default null, p_detail jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_only();
  insert into public.admin_audit_log (admin_id, action, target_user, detail)
  values (auth.uid(), left(coalesce(p_action, ''), 80), p_target, coalesce(p_detail, '{}'::jsonb));
end $$;

-- 2) Histórico de pagamentos do próprio usuário ------------------------------
create or replace function public.my_payments() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NAO_AUTORIZADO'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'status', status, 'amount', amount, 'created_at', created_at)
      order by created_at desc)
    from (select * from public.payments where user_id = auth.uid()
          order by created_at desc limit 50) t), '[]'::jsonb);
end $$;

-- 3) Funil de monetização (admin) --------------------------------------------
create or replace function public.admin_funnel() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_only();
  return jsonb_build_object(
    'users', (select count(*) from profiles),
    'created_contract', (select count(distinct professional_id) from contracts),
    'signed_contract', (select count(distinct professional_id) from contracts where signed_at is not null),
    'payers', (select count(distinct user_id) from payments where status = 'approved'),
    'revenue_30d', coalesce((select sum(amount) from payments
      where status = 'approved' and created_at >= now() - interval '30 days'), 0),
    'revenue_total', coalesce((select sum(amount) from payments where status = 'approved'), 0),
    'pro_active', (select count(*) from profiles
      where plan = 'pro' and (pro_until is null or pro_until > now())),
    'pro_expired', (select count(*) from profiles
      where plan = 'pro' and pro_until is not null and pro_until <= now())
  );
end $$;

revoke all on function public.log_admin_action(text, uuid, jsonb) from public, anon;
revoke all on function public.my_payments() from public, anon;
revoke all on function public.admin_funnel() from public, anon;
grant execute on function public.log_admin_action(text, uuid, jsonb) to authenticated;
grant execute on function public.my_payments() to authenticated;
grant execute on function public.admin_funnel() to authenticated;

commit;

-- Pendências relacionadas (fora desta migração, ver ONDA2.md):
--   - Chamar log_admin_action nas ações do painel (front) após aplicar.
--   - Desligar Edge Functions antigas create-pix/mp-webhook (R$ 12).
--   - Lembretes automáticos de vencimento exigem infra externa (cron +
--     provedor de e-mail/WhatsApp); desenho no relatório da Onda 2.
