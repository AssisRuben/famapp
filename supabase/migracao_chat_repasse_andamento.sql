-- ============================================================
-- CHAT WHATSAPP — prazo do repasse: 3 min no 1º contato, 15 min no
-- meio do atendimento (10/12/2026). Idempotente. Rodar DEPOIS de
-- migracao_chat_distribuicao.sql.
--
-- Decisão do usuário (10/12/2026): "O repasse de 3 minutos é apenas para
-- a primeira msg. Cliente mandou msg, o vendedor não respondeu em 3' vai
-- para o próximo. Já dentro do mesmo atendimento, se demorar mais de
-- 15', passa para o próximo."
--
-- "Mesmo atendimento": a loja já mandou alguma mensagem para o cliente
-- (pelo app ou pelo celular) no mesmo dia e depois do último "Resolver".
-- Cliente que volta depois de resolvido, ou em outro dia, é 1º contato
-- de novo (3 min).
-- Em 10/12, 65 dos 82 repasses foram no meio do atendimento.
--
-- Para mudar:  update chat_config set repasse_andamento_min = 20 where id = 1;
-- Sem repasse no meio do atendimento: ... set repasse_andamento_min = null ...
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_distribuir_pendentes()') is null then
    raise exception 'Rode antes migracao_chat_distribuicao.sql.';
  end if;
end $$;

alter table chat_config add column if not exists repasse_andamento_min integer default 15;
alter table chat_config drop constraint if exists chat_config_repasse_andamento_min_check;
alter table chat_config add constraint chat_config_repasse_andamento_min_check
  check (repasse_andamento_min is null or repasse_andamento_min >= 1);

-- A espera que começou em p_inicio é no meio de um atendimento?
create or replace function chat_espera_em_andamento(p_conversa bigint, p_inicio timestamptz)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from chat_mensagens m
    where m.conversa_id = p_conversa and m.direcao = 'enviada' and m.status <> 'falhou'
      and m.criado_em < p_inicio
      and m.criado_em >= greatest(
        date_trunc('day', p_inicio at time zone 'America/Fortaleza') at time zone 'America/Fortaleza',
        coalesce((select max(e.criado_em) from chat_eventos e
                  where e.conversa_id = p_conversa and e.tipo = 'resolveu' and e.criado_em < p_inicio), '-infinity')
      )
  )
$$;

-- Minutos até o repasse desta espera (null = não repassa).
create or replace function chat_prazo_repasse(p_conversa bigint, p_inicio timestamptz)
returns integer language sql stable security definer set search_path = public, pg_temp as $$
  select case when chat_espera_em_andamento(p_conversa, p_inicio)
              then cfg.repasse_andamento_min else cfg.repasse_min end
  from chat_config cfg where cfg.id = 1
$$;

-- Igual à de migracao_chat_distribuicao.sql; o prazo do repasse agora
-- vem de chat_prazo_repasse (3 min no 1º contato, 15 no andamento).
create or replace function chat_distribuir_pendentes()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; r record; v_para uuid; v_ja uuid[]; v_motivo text; v_avisos jsonb := '[]'::jsonb;
begin
  select * into cfg from chat_config where id = 1;
  if not coalesce(cfg.distribuir, false) then return; end if;
  if not exists (
    select 1 from chat_plantao pl join profiles p on p.id = pl.usuario and p.role = 'vendedor' where pl.ate > now()
  ) then
    return;
  end if;
  perform chat_travar();

  for r in
    select c.id, c.responsavel, c.ultimo_responsavel, c.esperando_desde
    from chat_conversas c
    left join profiles p on p.id = c.responsavel
    where c.situacao = 'aberta' and not c.nao_atendimento and c.esperando_desde is not null
      and (
        c.responsavel is null
        or (p.role = 'vendedor' and (
          not chat_em_atendimento(c.responsavel)
          or coalesce(clock_timestamp() - greatest(c.atribuida_em, c.esperando_desde)
                        >= make_interval(mins => chat_prazo_repasse(c.id, c.esperando_desde)), false)
        ))
      )
    order by c.esperando_desde
  loop
    if chat_em_atendimento(r.responsavel) then
      -- sem resposta no prazo: vai para quem ainda não teve esta espera
      select array_agg(distinct x) into v_ja from (
        select e.responsavel as x from chat_eventos e
        where e.conversa_id = r.id and e.criado_em >= r.esperando_desde
          and e.tipo in ('distribuiu', 'repassou', 'assumiu')
        union all select r.responsavel
      ) s where x is not null;
      v_para := chat_proximo_vendedor(v_ja);
      v_motivo := 'repassou';
    else
      -- fila, ou dono que saiu
      v_para := case when chat_em_atendimento(r.ultimo_responsavel) then r.ultimo_responsavel
                     else chat_proximo_vendedor(array_remove(array[r.responsavel], null)) end;
      v_motivo := 'distribuiu';
    end if;
    continue when v_para is null;

    if chat_passar(r.id, v_para, v_motivo) then
      v_avisos := v_avisos || jsonb_build_object('usuario', v_para, 'conversa', r.id, 'motivo', v_motivo);
    end if;
  end loop;

  perform chat_avisar_donos(v_avisos);
end $$;

-- Igual à de migracao_chat_distribuicao.sql; "repassadas sem resposta
-- em 3 min" virou "sem resposta no prazo" (agora são dois prazos).
create or replace function chat_resumo_dia(p_dia date)
returns text language plpgsql stable security definer set search_path = public, pg_temp as $$
declare d jsonb; l jsonb; v_abertas integer; v_texto text; v_pessoas text; v_celular jsonb;
begin
  d := chat_performance_dados(p_dia, p_dia);
  select x into l from jsonb_array_elements(d->'linhas') x where x->>'tipo' = 'loja';
  select count(*) into v_abertas
  from chat_esperas e join chat_conversas c on c.id = e.conversa_id and not c.nao_atendimento
  where (e.inicio at time zone 'America/Fortaleza')::date = p_dia
    and (e.fim is null or (e.fim at time zone 'America/Fortaleza')::date > p_dia);
  if (l->>'respostas')::integer = 0 and (l->>'mensagens')::integer = 0 and v_abertas = 0 then return null; end if;

  v_texto := '💬 *WHATSAPP*' || E'\n'
    || E'\n📨 ' || chat_qtd(l->>'conversas', 'conversa', 'conversas')
    || case when (l->>'clientes')::integer > 0 then ' · ' || chat_qtd(l->>'clientes', 'cliente do cadastro', 'clientes do cadastro') else '' end
    || ' · ' || chat_qtd(l->>'mensagens', 'mensagem', 'mensagens');
  if (l->>'respostas')::integer > 0 then
    v_texto := v_texto
      || E'\n⏱️ *' || round(100.0 * (l->>'no_prazo')::integer / (l->>'respostas')::integer) || '%* respondido em até ' || (d->>'limite_min') || ' min (' || (l->>'no_prazo') || ' de ' || (l->>'respostas') || ')'
      || E'\n🥇 1ª resposta: ' || chat_fmt_min((l->>'primeira_mediana')::numeric) || ' · média ' || chat_fmt_min((l->>'tempo_medio')::numeric)
      || ' · maior espera ' || chat_fmt_min((l->>'maior_espera')::numeric);
  end if;
  if (l->>'recebidas')::integer > 0 then
    v_texto := v_texto || E'\n🔀 Distribuídas: ' || (l->>'recebidas')
      || case when (l->>'repassadas')::integer > 0
           then ' · ' || chat_qtd(l->>'repassadas', 'repassada', 'repassadas') || ' sem resposta no prazo'
           else '' end;
  end if;
  v_texto := v_texto || E'\n⏰ Alertas: ' || (l->>'alertas')
    || case when (l->>'alertas_fila')::integer > 0 then ' (' || (l->>'alertas_fila') || ' na fila)' else '' end
    || E'\n' || case when v_abertas = 0 then '✅ Ninguém ficou sem resposta'
                     else '🌙 *' || v_abertas || '* sem resposta no fim do dia' end;
  if (l->>'compraram')::integer > 0 then
    v_texto := v_texto || E'\n🛒 ' || chat_qtd(l->>'compraram', 'cliente comprou', 'clientes compraram') || ' depois do chat · '
      || 'R$ ' || replace(replace(replace(trim(to_char((l->>'valor')::numeric, 'FM999,999,990.00')), ',', '#'), '.', ','), '#', '.')
      || ' (até agora; a conta vai até 48 h)';
  end if;

  -- por vendedor: % no prazo, depois quem respondeu mais
  select string_agg(
    case when x->>'nome' like 'Gestor(a)%' then 'Gestor(a)' else initcap(lower(split_part(btrim(x->>'nome'), ' ', 1))) end
    || ' — ' || chat_qtd(x->>'respostas', 'resposta', 'respostas')
    || case when (x->>'respostas')::integer > 0
         then ' · ' || round(100.0 * (x->>'no_prazo')::integer / (x->>'respostas')::integer) || '% em até ' || (d->>'limite_min') || ' min'
           || ' · 1ª ' || chat_fmt_min((x->>'primeira_mediana')::numeric)
         else '' end
    || case when (x->>'recebidas')::integer > 0 then ' · 📥 ' || (x->>'recebidas') else '' end
    || case when (x->>'repassadas')::integer > 0 then ' · ↪️ ' || (x->>'repassadas') else '' end
    || case when (x->>'resolvidas')::integer > 0 then ' · ' || chat_qtd(x->>'resolvidas', 'resolvida', 'resolvidas') else '' end
    || case when (x->>'alertas')::integer > 0 then ' · ⏰ ' || (x->>'alertas') else '' end,
    E'\n' order by (x->>'no_prazo')::numeric / greatest((x->>'respostas')::integer, 1) desc, (x->>'respostas')::integer desc
  ) into v_pessoas
  from jsonb_array_elements(d->'linhas') x
  where x->>'tipo' = 'pessoa' and ((x->>'respostas')::integer > 0 or (x->>'repassadas')::integer > 0);
  if v_pessoas is not null then
    v_texto := v_texto || E'\n\n' || v_pessoas;
    if v_pessoas like '%↪️%' or v_pessoas like '%📥%' then
      v_texto := v_texto || E'\n_📥 recebidas na distribuição · ↪️ passaram adiante sem resposta_';
    end if;
  end if;

  select x into v_celular from jsonb_array_elements(d->'linhas') x where x->>'tipo' = 'celular';
  if (v_celular->>'respostas')::integer > 0 then
    v_texto := v_texto || E'\n📱 Pelo celular da loja (sem autor): ' || (v_celular->>'respostas');
  end if;
  return v_texto;
end $$;

revoke execute on function chat_espera_em_andamento(bigint, timestamptz), chat_prazo_repasse(bigint, timestamptz)
from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- quem está esperando agora e qual prazo vale:
-- select c.id, coalesce(c.nome_whatsapp, '?') as nome, c.esperando_desde,
--   chat_espera_em_andamento(c.id, c.esperando_desde) as andamento,
--   chat_prazo_repasse(c.id, c.esperando_desde) as prazo_min
-- from chat_conversas c where c.esperando_desde is not null and c.situacao = 'aberta' and not c.nao_atendimento;
