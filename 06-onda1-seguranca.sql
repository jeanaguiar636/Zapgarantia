-- ============================================================================
-- ZapGarantia — Onda 1: segurança da monetização e do documento assinado
-- Migração PREPARADA em 22/12/2026. NÃO aplicar sem os pré-requisitos abaixo.
--
-- Resolve (auditoria C2/C3):
--   1. PRO vencido continua ilimitado no banco (trigger ignorava pro_until).
--   2. Limite grátis contava contratos existentes: excluir liberava vaga.
--   3. Dono podia excluir contrato já assinado (destruir a prova).
--
-- PRÉ-REQUISITOS OBRIGATÓRIOS ANTES DE RODAR NO SUPABASE:
--   a) Exportar o schema real de produção (tabelas, policies, funções, triggers)
--      e versionar no repositório. O schema de produção NÃO está no repo
--      (auditoria C1): esta migração foi escrita a partir dos SQL 01–05 e do
--      uso no front-end, e pode divergir do banco real.
--   b) Backup completo do banco (e teste de restauração) antes de aplicar.
--   c) Conferir no banco real:
--        - profiles.plan (text) e profiles.pro_until (timestamptz) existem;
--        - contracts.professional_id, contracts.signed_at existem;
--        - nome do trigger atual de limite (esperado: trg_free_limit);
--        - contas com plan='pro' e pro_until NULL: nesta migração elas são
--          tratadas como PRO sem vencimento (legado/vitalício). Revisar a lista
--          antes: quem pagou R$ 18 e deveria vencer precisa ter pro_until
--          preenchido, senão continua ilimitado.
--   d) Rodar primeiro em ambiente de teste/staging, se houver; senão, em
--      horário de baixo uso, com o backup do item (b) em mãos.
--   e) Depois de aplicar, testar: conta grátis criando o 3º termo (deve
--      barrar), conta PRO vencida (deve barrar), conta PRO ativa (libera),
--      excluir contrato assinado (deve barrar), excluir rascunho (libera,
--      mas NÃO devolve vaga do plano grátis).
--
-- Observação: o contador histórico é inicializado com a quantidade atual de
-- contratos de cada profissional. Termos criados e excluídos antes desta
-- migração não são recuperáveis; quem já excluiu para liberar vaga começa
-- com o contador no número atual.
-- ============================================================================

begin;

-- 1) Contador histórico de termos criados (nunca decrementa) -----------------
alter table public.profiles
  add column if not exists contracts_created_total integer not null default 0;

update public.profiles p
set contracts_created_total = greatest(
  p.contracts_created_total,
  (select count(*) from public.contracts c where c.professional_id = p.id)
);

-- 2) Limite do plano grátis considerando o vencimento do PRO -----------------
create or replace function public.enforce_free_limit() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_plan text;
  v_pro_until timestamptz;
  v_total integer;
begin
  -- trava a linha do perfil para evitar corrida entre inserts simultâneos
  select plan, pro_until, contracts_created_total
    into v_plan, v_pro_until, v_total
    from public.profiles
   where id = new.professional_id
     for update;

  if not found then
    raise exception 'PERFIL_NAO_ENCONTRADO';
  end if;

  -- PRO ativo: plano pro e (sem vencimento = legado/vitalício, ou não vencido)
  if v_plan = 'pro' and (v_pro_until is null or v_pro_until > now()) then
    return new;
  end if;

  if coalesce(v_total, 0) >= 2 then
    raise exception 'LIMITE_GRATUITO: assine o plano PRO para criar mais termos';
  end if;

  return new;
end $$;

drop trigger if exists trg_free_limit on public.contracts;
create trigger trg_free_limit
  before insert on public.contracts
  for each row execute function public.enforce_free_limit();

-- 3) Incrementa o contador a cada termo criado (excluir não devolve vaga) ----
create or replace function public.count_contract_created() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.profiles
     set contracts_created_total = contracts_created_total + 1
   where id = new.professional_id;
  return new;
end $$;

drop trigger if exists trg_count_contract_created on public.contracts;
create trigger trg_count_contract_created
  after insert on public.contracts
  for each row execute function public.count_contract_created();

-- 4) Proibir excluir contrato assinado ---------------------------------------
create or replace function public.prevent_signed_contract_delete() returns trigger
language plpgsql set search_path = public as $$
begin
  if old.signed_at is not null then
    raise exception 'DOCUMENTO_ASSINADO: contrato assinado não pode ser excluído';
  end if;
  return old;
end $$;

drop trigger if exists trg_prevent_signed_contract_delete on public.contracts;
create trigger trg_prevent_signed_contract_delete
  before delete on public.contracts
  for each row execute function public.prevent_signed_contract_delete();

-- Defesa em profundidade: a policy de exclusão também barra assinados.
-- (Se a policy atual tiver outro nome em produção, ajustar após o item (a).)
drop policy if exists "contracts_delete" on public.contracts;
create policy "contracts_delete" on public.contracts
  for delete using (professional_id = auth.uid() and signed_at is null);

commit;

-- ============================================================================
-- Pendências relacionadas (fora desta migração, ver ONDA1.md):
--   - Desligar as Edge Functions antigas create-pix/mp-webhook (R$ 12, PRO sem
--     vencimento) se ainda estiverem publicadas; manter só o Worker (R$ 18).
--   - Conferir RLS das demais tabelas e a leitura pública de profiles (C9).
--   - Admin excluir usuário com contratos assinados passará a falhar por
--     desenho (retenção da prova); definir processo de exclusão com registro
--     antes de qualquer remoção definitiva.
-- ============================================================================
