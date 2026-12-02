-- ============================================================
-- Travas das vendas complementares (01/12/2026)
--
-- Auditoria de set-nov/2026: havia produto controlado marcado, compra em
-- CPF de vendedor, lançamento dias depois e venda cancelada contando no
-- ranking.
--
-- Vale pra VENDA de 05/12/2026 em diante (começo de uma semana nova); o
-- que já foi marcado antes não muda. Regras pro vendedor:
--   1. controlado, antimicrobiano e taxa não podem ser marcados;
--   2. compra em CPF de vendedor não pode;
--   3. venda cancelada/devolvida não pode, e sai do ranking;
--   4. só no mesmo dia da venda (data de Brasília). Vale também pra
--      "clientes ofertados". Reverte a liberação de 01/09/2026.
-- O GESTOR pode marcar exceção de 2 e 4. 1 e 3 valem pra todos.
--
-- Decisão do gestor (01/12/2026): qualquer produto da nota pode ser
-- complementar, inclusive em nota de um produto só ou com todos marcados
-- (venda por ligação, oferecida pelo vendedor, conta inteira).
--
-- Não trata "mesmo item em dois prêmios" (venda adicional + complementar):
-- decisão em aberto.
--
-- Idempotente. O app antigo continua funcionando: só recebe erro ao tentar
-- salvar o que não pode.
-- ============================================================

create or replace function fn_complementares_travas_desde()
returns date language sql immutable as $$ select date '2026-12-05' $$;

-- linha de nota que conta como produto (taxa/uso e consumo não contam)
create or replace function fn_complementar_conta_produto(p_nome text, p_grupo text)
returns boolean language sql immutable as $$
  select upper(coalesce(p_nome, '')) not like 'TAXA%'
     and upper(coalesce(trim(p_grupo), '')) not like 'USO OU CONSUMO%'
$$;

-- Controlado/antimicrobiano: lista da Trier, grupo, ou nome (mesmos nomes
-- de vw_vendas_antimicrobiano_recente: há cadastro duplicado sem lista).
create or replace function fn_complementar_exige_receita(p_nome text, p_grupo text, p_lista text)
returns boolean language sql immutable as $$
  select nullif(trim(p_lista), '') is not null
    or coalesce(p_grupo, '') ilike '%CONTROLADOS%'
    or coalesce(p_grupo, '') ilike '%ANTIMICROBIANOS%'
    or coalesce(p_nome, '') ~* '(amoxicilina|azitromicina|cefalexina|ciprofloxacino|doxiciclina|claritromicina|penicilina|sulfametoxazol|norfloxacino|metronidazol|levofloxacino|fluconazol|cefadroxila|eritromicina|ampicilina|cefaclor)'
$$;

-- Motivo de o item NÃO poder ser marcado (null = pode). Não olha a regra 4
-- (a tela trata o dia inteiro).
create or replace function fn_complementar_motivo_bloqueio(p_item_id bigint, p_gestor boolean)
returns text
language plpgsql stable security definer set search_path = public
as $$
declare
  r record;
begin
  select v.data_emissao, v.tipo_cancelamento, v.numero_nota_origem,
         pc.nome, pc.grupo, pc.tipo_lista,
         regexp_replace(coalesce(c.numero_cpf_cnpj, ''), '[^0-9]', '', 'g') as cpf
    into r
  from venda_itens vi
  join vendas v on v.id = vi.venda_id
  left join produto_catalogo pc on pc.codigo = vi.codigo_produto
  left join clientes c on c.codigo = v.codigo_cliente
  where vi.id = p_item_id;

  if not found or r.data_emissao < fn_complementares_travas_desde() then
    return null;
  end if;
  if r.tipo_cancelamento is not null or r.numero_nota_origem is not null then
    return 'Venda cancelada ou devolvida';
  end if;
  if not fn_complementar_conta_produto(r.nome, r.grupo) then
    return 'Taxa não é produto';
  end if;
  if fn_complementar_exige_receita(r.nome, r.grupo, r.tipo_lista) then
    return 'Produto com retenção de receita';
  end if;
  if p_gestor then
    return null;
  end if;
  if length(r.cpf) = 11 and exists (
    select 1 from vendedores vd
    where regexp_replace(coalesce(vd.numero_cpf, ''), '[^0-9]', '', 'g') = r.cpf
  ) then
    return 'Compra em CPF de vendedor';
  end if;
  return null;
end;
$$;

create or replace function fn_usuario_gestor()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor')
$$;

-- O app chama pra mostrar o cadeado e o motivo na tela.
drop function if exists fn_complementar_situacao_itens(bigint[]);
create function fn_complementar_situacao_itens(p_itens bigint[])
returns table (venda_item_id bigint, motivo text)
language sql stable security definer set search_path = public
as $$
  select vi.id,
         fn_complementar_motivo_bloqueio(vi.id, fn_usuario_gestor())
  from venda_itens vi
  where vi.id = any (p_itens)
    and exists (select 1 from profiles p where p.id = auth.uid())
$$;

revoke execute on function fn_complementar_motivo_bloqueio(bigint, boolean) from public;
revoke execute on function fn_complementar_situacao_itens(bigint[]) from public;
grant execute on function fn_complementar_situacao_itens(bigint[]) to authenticated;

-- ---------- Trava ao marcar ----------
create or replace function fn_venda_item_complementar_trava()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  v_gestor boolean := fn_usuario_gestor();
  v_data date;
  v_motivo text;
begin
  select v.data_emissao into v_data
  from venda_itens vi join vendas v on v.id = vi.venda_id
  where vi.id = new.venda_item_id;

  if v_data is null or v_data < fn_complementares_travas_desde() then
    return new;
  end if;

  v_motivo := fn_complementar_motivo_bloqueio(new.venda_item_id, v_gestor);
  if v_motivo is not null then
    raise exception 'Não dá pra marcar como complementar: %.', v_motivo;
  end if;

  if not v_gestor and v_data <> (now() at time zone 'America/Sao_Paulo')::date then
    raise exception 'Complementar só pode ser marcado no mesmo dia da venda.';
  end if;

  return new;
end;
$$;

drop trigger if exists trg_venda_item_complementar_trava on venda_item_complementar;
create trigger trg_venda_item_complementar_trava
before insert on venda_item_complementar
for each row execute function fn_venda_item_complementar_trava();

-- ---------- Clientes ofertados: só no mesmo dia (gestor corrige) ----------
create or replace function fn_oferta_complementar_trava()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if new.data >= fn_complementares_travas_desde()
     and new.data <> (now() at time zone 'America/Sao_Paulo')::date
     and not fn_usuario_gestor() then
    raise exception 'Clientes ofertados só podem ser informados no próprio dia.';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_oferta_complementar_trava on venda_complementar_oferta_diaria;
create trigger trg_oferta_complementar_trava
before insert or update on venda_complementar_oferta_diaria
for each row execute function fn_oferta_complementar_trava();

-- ---------- Ranking sem venda cancelada ----------
-- Base: migracao_venda_complementar_atendimentos.sql. Única mudança: o
-- filtro de tipo_cancelamento (vale pro histórico também).
create or replace view vw_venda_complementar_marcada as
select
  vic.venda_item_id,
  vic.codigo_vendedor,
  vd.nome as nome_vendedor,
  v.data_emissao,
  vi.valor_total_liquido as valor,
  vi.codigo_produto,
  v.id as venda_id
from venda_item_complementar vic
join venda_itens vi on vi.id = vic.venda_item_id
join vendas v on v.id = vi.venda_id and v.tipo_cancelamento is null
left join vendedores vd on vd.codigo = vic.codigo_vendedor;

alter view vw_venda_complementar_marcada set (security_invoker = false);

-- Sobra de uma versão anterior deste arquivo (regra do produto principal,
-- retirada em 01/12/2026 por decisão do gestor).
drop function if exists fn_complementar_produtos_nota(bigint);

-- Conferência: 2 gatilhos, view filtrando cancelada e sem a regra do principal
select
  (select count(*) from pg_trigger
    where tgname in ('trg_venda_item_complementar_trava', 'trg_oferta_complementar_trava')) as gatilhos,
  pg_get_viewdef('vw_venda_complementar_marcada'::regclass) like '%tipo_cancelamento%' as ranking_sem_cancelada,
  (select prosrc not like '%principal%' from pg_proc where proname = 'fn_venda_item_complementar_trava') as sem_regra_principal,
  fn_complementares_travas_desde() as valem_desde;
