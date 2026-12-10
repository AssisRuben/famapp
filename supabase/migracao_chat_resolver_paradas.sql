-- ============================================================
-- CHAT WHATSAPP — resolve sozinho a conversa parada (10/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_inatividade.sql (refaz
-- chat_alertas_espera a partir da versão de lá).
--
-- Decisão do usuário (10/12/2026): a "Fila" (agora "Sem dono" no app)
-- tinha 253 conversas abertas, 234 paradas há mais de 1 dia — respondidas,
-- mas ninguém tocou em "Resolver". A Wanessa achava confuso.
--
-- Regra: conversa aberta, ninguém esperando resposta, última mensagem da
-- LOJA, há mais de chat_config.resolver_parada_h (24) horas -> resolvida,
-- igual ao botão "Resolver" (sem dono, sem não lidas). O histórico grava
-- 'resolveu' sem usuário: não conta como resolvida de ninguém na
-- performance. Se o cliente escrever de novo, a conversa reabre e entra
-- na distribuição como 1º contato (3 min).
-- Última mensagem do CLIENTE nunca é resolvida sozinha.
--
-- Roda a cada minuto dentro de chat_alertas_espera (n8n), sem mudança no n8n.
-- Para mudar:   update chat_config set resolver_parada_h = 48 where id = 1;
-- Para desligar: update chat_config set resolver_parada_h = null where id = 1;
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_desligar_inativos()') is null then
    raise exception 'Rode antes migracao_chat_inatividade.sql.';
  end if;
end $$;

alter table chat_config add column if not exists resolver_parada_h integer default 24;
alter table chat_config drop constraint if exists chat_config_resolver_parada_h_check;
alter table chat_config add constraint chat_config_resolver_parada_h_check
  check (resolver_parada_h is null or resolver_parada_h >= 1);

-- Quantas resolveu.
create or replace function chat_resolver_paradas()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare v_horas integer; n integer;
begin
  select resolver_parada_h into v_horas from chat_config where id = 1;
  if v_horas is null then return 0; end if;
  perform chat_travar();
  update chat_conversas set situacao = 'resolvida', responsavel = null, nao_lidas = 0, resolvida_em = clock_timestamp()
  where situacao = 'aberta' and esperando_desde is null
    and ultima_msg_direcao = 'enviada'
    and ultima_msg_em < now() - make_interval(hours => v_horas);
  get diagnostics n = row_count;
  return n;
end $$;

-- Igual à de migracao_chat_inatividade.sql, mais chat_resolver_paradas()
-- no começo.
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; v_tem_plantao boolean;
begin
  perform chat_resolver_paradas();
  perform chat_desligar_inativos();
  perform chat_distribuir_pendentes();
  if not chat_loja_aberta() then return jsonb_build_object('pushes', '[]'::jsonb); end if;
  select * into cfg from chat_config where id = 1;
  select exists (
    select 1 from chat_plantao pl join profiles p on p.id = pl.usuario
    where pl.ate > now() and p.expo_push_token is not null
  ) into v_tem_plantao;

  with novas as (
    update chat_conversas c set alerta_em = now()
    where c.esperando_desde is not null and c.alerta_em is null and not c.nao_atendimento
      and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_min
    returning c.id, c.responsavel
  ), marcadas as (
    update chat_esperas e set alerta_em = now(), responsavel_no_alerta = n.responsavel
    from novas n where e.conversa_id = n.id and e.fim is null
    returning e.conversa_id
  ), gestor as (
    -- exige alerta_em na espera: as antigas (sem push retroativo) ficam fora
    update chat_esperas e set alerta_gestor_em = now()
    from chat_conversas c
    where e.conversa_id = c.id and e.fim is null and e.alerta_em is not null and e.alerta_gestor_em is null
      and c.esperando_desde is not null and not c.nao_atendimento
      and cfg.alerta_gestor_min is not null
      and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_gestor_min
    returning c.id
  ), destinos as (
    select n.id, p.expo_push_token as token, cfg.alerta_min as minutos
    from novas n
    join profiles p on p.expo_push_token is not null and (
      p.id = n.responsavel
      or (
        not exists (select 1 from profiles r where r.id = n.responsavel and r.expo_push_token is not null)
        and case when v_tem_plantao
          then exists (select 1 from chat_plantao pl where pl.usuario = p.id and pl.ate > now())
          else p.role = 'vendedor' end
      )
    )
    union
    select g.id, p.expo_push_token, cfg.alerta_gestor_min
    from gestor g join profiles p on p.role = 'gestor' and p.expo_push_token is not null
  ), com_nome as (
    select d.token, d.id, max(d.minutos) as minutos,
      coalesce(nullif(initcap(lower(array_to_string((string_to_array(btrim(cl.nome), ' '))[1:2], ' '))), ''),
               nullif(c.nome_whatsapp, ''), 'Um cliente') as nome
    from destinos d
    join chat_conversas c on c.id = d.id
    left join clientes cl on cl.codigo = c.codigo_cliente
    group by d.token, d.id, cl.nome, c.nome_whatsapp
  ), por_aparelho as (
    select token, count(*) as total, min(nome) as nome, max(minutos) as minutos from com_nome group by token
  )
  select jsonb_agg(jsonb_build_object(
    'to', token,
    'title', case when total = 1 then nome || ' está sem resposta' else total || ' clientes sem resposta' end,
    'body', 'Esperando há mais de ' || minutos || ' min no Chat WhatsApp.'
  )) into v from por_aparelho;
  return jsonb_build_object('pushes', coalesce(v, '[]'::jsonb));
end $$;

revoke execute on function chat_resolver_paradas() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- AGORA: limpa as antigas (mostra quantas) ----------
select chat_resolver_paradas() as resolvidas_agora;

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- o que sobrou sem dono:
-- select count(*) from chat_conversas where situacao = 'aberta' and responsavel is null;
