-- ============================================================
-- CHAT WHATSAPP — performance por vendedor (30/11/2026). Idempotente.
-- Rodar DEPOIS de migracao_chat_alertas.sql.
--
-- Traz: horário da loja definitivo, "Estou em atendimento" (quem recebe o
-- alerta da fila), push pro gestor aos 10 min, chat_performance() (dentro
-- do Relatório mensal) e chat_resumo_dia() (mensagem das 22:20 no WhatsApp).
--
-- Quem vê: gestor, todos; vendedor, o próprio resultado e o da loja.
-- Crédito é de quem RESPONDEU, não do responsável. Conversa marcada "não é
-- atendimento" fica fora de tudo. Tempos contam só com a loja aberta.
-- ============================================================

-- Com migracao_chat_distribuicao.sql instalada, rodar este arquivo de novo
-- desfaria a distribuição (plantão, alertas, performance): para aqui.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'chat_config' and column_name = 'repasse_min') then
    raise exception 'A distribuição já está instalada. Rode migracao_chat_distribuicao.sql, não este arquivo.';
  end if;
end $$;

-- ---------- HORÁRIO (informado pelo usuário em 30/11/2026) ----------
-- Só troca o padrão provisório (8h-22h); ajuste feito à mão é respeitado.
update chat_horario set abre = '07:30', fecha = case when dia = 0 then time '21:00' else time '22:00' end
where abre = '08:00' and fecha = '22:00';

-- ---------- GESTOR AOS 10 MIN ----------
alter table chat_config add column if not exists alerta_gestor_min integer default 10;
alter table chat_esperas add column if not exists alerta_gestor_em timestamptz;

-- ---------- ESTOU EM ATENDIMENTO ----------
-- Vale até a loja fechar; no dia seguinte é ligar de novo.
create table if not exists chat_plantao (
  usuario uuid primary key references auth.users(id) on delete cascade,
  ate timestamptz not null
);
alter table chat_plantao enable row level security;
revoke all on chat_plantao from anon;
revoke insert, update, delete, truncate on chat_plantao from authenticated;
drop policy if exists "chat_plantao: le o proprio" on chat_plantao;
create policy "chat_plantao: le o proprio" on chat_plantao for select using (usuario = auth.uid());

create or replace function chat_definir_plantao(p_ativo boolean)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_ate timestamptz; v_agora timestamp := now() at time zone 'America/Fortaleza';
begin
  if not chat_pode_ver() then raise exception 'Usuário sem perfil.'; end if;
  if not p_ativo then
    delete from chat_plantao where usuario = auth.uid();
    return;
  end if;
  select (v_agora::date + h.fecha) at time zone 'America/Fortaleza' into v_ate
  from chat_horario h where h.dia = extract(dow from v_agora)::integer;
  -- fora do horário (ou dia fechado): vale por 4 h
  if v_ate is null or v_ate <= now() then v_ate := now() + interval '4 hours'; end if;
  insert into chat_plantao (usuario, ate) values (auth.uid(), v_ate)
  on conflict (usuario) do update set ate = excluded.ate;
end $$;

-- ---------- ALERTAS (substitui a versão de migracao_chat_alertas.sql) ----------
-- 5 min: responsável; na fila (ou responsável sem aparelho), quem está "em
-- atendimento"; se ninguém ligou, todos os vendedores. 10 min: gestores.
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; v_tem_plantao boolean;
begin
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

-- ---------- PERFORMANCE ----------
-- {limite_min, gravando_desde, linhas:[{tipo, usuario, nome, ...}], horas:[24 contagens]}
--   tipo 'pessoa'  = quem respondeu pelo app
--   tipo 'celular' = respostas pelo celular da loja (sem autor) — só gestor
--   tipo 'loja'    = tudo junto
-- Sem controle de acesso: só chat_performance (app) e o n8n chamam.
create or replace function chat_performance_dados(p_ini date, p_fim date)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v_ini timestamptz; v_fim timestamptz; v_linhas jsonb; v_horas jsonb; cfg chat_config;
begin
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 366 then
    raise exception 'Período inválido (máximo de 1 ano).';
  end if;
  v_ini := p_ini::timestamp at time zone 'America/Fortaleza';
  v_fim := (p_fim + 1)::timestamp at time zone 'America/Fortaleza';
  select * into cfg from chat_config where id = 1;

  with conv as (
    select id, codigo_cliente from chat_conversas where not nao_atendimento
  ),
  -- ---- esperas iniciadas no período
  esp as (
    select e.*,
      case when e.fim is not null then chat_minutos_abertos(e.inicio, e.fim) end as minutos,
      case when e.fim is not null and e.alerta_em is not null then chat_minutos_abertos(e.alerta_em, e.fim) end as min_apos_alerta,
      -- 1ª espera do cliente no dia = "primeira resposta"
      row_number() over (
        partition by e.conversa_id, (e.inicio at time zone 'America/Fortaleza')::date order by e.inicio
      ) = 1 as primeira,
      -- virou o dia sem resposta
      case
        when e.fim is null then (e.inicio at time zone 'America/Fortaleza')::date < (now() at time zone 'America/Fortaleza')::date
        else (e.inicio at time zone 'America/Fortaleza')::date < (e.fim at time zone 'America/Fortaleza')::date
      end as virou_dia
    from chat_esperas e join conv on conv.id = e.conversa_id
    where e.inicio >= v_ini and e.inicio < v_fim
  ),
  resp as (
    select *, case when respondido_por is null then 'celular' else respondido_por::text end as quem
    from esp where fim_motivo = 'resposta'
  ),
  tempos as (
    select case when grouping(quem) = 1 then 'loja' else quem end as chave,
      count(*) as respostas,
      percentile_cont(0.5) within group (order by minutos) filter (where primeira) as primeira_mediana,
      avg(minutos) as tempo_medio,
      count(*) filter (where minutos <= cfg.alerta_min) as no_prazo,
      max(minutos) as maior_espera,
      avg(min_apos_alerta) as apos_alerta
    from resp group by grouping sets ((quem), ())
  ),
  alertas as (
    select case when grouping(responsavel_no_alerta) = 1 then 'loja' else coalesce(responsavel_no_alerta::text, 'fila') end as chave,
      count(*) filter (where alerta_em is not null) as alertas,
      count(*) filter (where alerta_em is not null and responsavel_no_alerta is null) as alertas_fila,
      count(*) filter (where virou_dia) as viraram_dia
    from esp group by grouping sets ((responsavel_no_alerta), ())
  ),
  -- ---- mensagens enviadas
  env as (
    select m.*, conv.codigo_cliente, coalesce(m.autor::text, 'celular') as quem
    from chat_mensagens m join conv on conv.id = m.conversa_id
    where m.direcao = 'enviada' and m.criado_em >= v_ini and m.criado_em < v_fim
  ),
  volume as (
    select case when grouping(quem) = 1 then 'loja' else quem end as chave,
      count(*) filter (where status <> 'falhou') as mensagens,
      count(*) filter (where status <> 'falhou' and tipo = 'audio') as audios,
      count(*) filter (where status <> 'falhou' and tipo = 'imagem') as fotos,
      count(*) filter (where status <> 'falhou' and tipo = 'documento') as documentos,
      count(*) filter (where status = 'falhou') as falhas,
      count(distinct conversa_id) filter (where status <> 'falhou') as conversas,
      count(distinct conversa_id) filter (where status <> 'falhou' and codigo_cliente is not null) as conversas_vinculadas,
      count(distinct codigo_cliente) filter (where status <> 'falhou') as clientes
    from env group by grouping sets ((quem), ())
  ),
  -- ---- assumir / resolver / reabrir
  evt as (
    select e.* from chat_eventos e join conv on conv.id = e.conversa_id
    where e.criado_em >= v_ini and e.criado_em < v_fim and e.usuario is not null
  ),
  eventos as (
    select case when grouping(usuario) = 1 then 'loja' else usuario::text end as chave,
      count(*) filter (where tipo = 'assumiu') as assumidas,
      count(*) filter (where tipo = 'resolveu') as resolvidas,
      count(*) filter (where tipo = 'resolveu' and exists (
        select 1 from chat_eventos r where r.conversa_id = evt.conversa_id and r.tipo = 'reabriu'
          and r.criado_em > evt.criado_em and r.criado_em <= evt.criado_em + interval '24 hours'
      )) as reabertas
    from evt group by grouping sets ((usuario), ())
  ),
  -- ---- compras até 48 h depois: crédito de quem falou por ÚLTIMO com o
  -- cliente antes da compra (uma compra nunca conta pra dois)
  compra as (
    select v.id, v.codigo_cliente,
      (v.data_emissao + coalesce(v.hora_emissao, time '23:59')) at time zone 'America/Fortaleza' as quando,
      sum(vi.valor_total_liquido) as valor,
      sum(vi.valor_total_liquido - vi.valor_total_custo) as margem
    from vendas v join venda_itens vi on vi.venda_id = v.id
    where v.tipo_cancelamento is null and v.codigo_cliente is not null
      and v.data_emissao >= p_ini and v.data_emissao <= p_fim + 2
    group by v.id, v.codigo_cliente, v.data_emissao, v.hora_emissao
    having sum(vi.valor_total_liquido) > 0
  ),
  credito as (
    select c.*, u.autor
    from compra c
    join lateral (
      select m.autor, m.criado_em from chat_mensagens m join conv on conv.id = m.conversa_id
      where conv.codigo_cliente = c.codigo_cliente and m.direcao = 'enviada' and m.autor is not null
        and m.status <> 'falhou' and m.criado_em <= c.quando and m.criado_em >= c.quando - interval '48 hours'
      order by m.criado_em desc limit 1
    ) u on u.criado_em >= v_ini and u.criado_em < v_fim
  ),
  resultado as (
    select case when grouping(autor) = 1 then 'loja' else autor::text end as chave,
      count(distinct codigo_cliente) as compraram, sum(valor) as valor, sum(margem) as margem
    from credito group by grouping sets ((autor), ())
  ),
  chaves as (
    select chave from tempos union select chave from volume union select chave from eventos
    union select chave from alertas where chave <> 'fila' union select chave from resultado union select 'loja'
  ),
  linhas as (
    select k.chave,
      case k.chave when 'loja' then 'loja' when 'celular' then 'celular' else 'pessoa' end as tipo,
      case k.chave when 'loja' then 'Loja' when 'celular' then 'Celular da loja'
        else coalesce(vd.nome, 'Gestor(a) da Farmácia') end as nome,
      t.respostas, t.primeira_mediana, t.tempo_medio, t.no_prazo, t.maior_espera, t.apos_alerta,
      a.alertas, a.alertas_fila, a.viraram_dia,
      vo.mensagens, vo.audios, vo.fotos, vo.documentos, vo.falhas, vo.conversas, vo.conversas_vinculadas, vo.clientes,
      ev.assumidas, ev.resolvidas, ev.reabertas, r.compraram, r.valor, r.margem
    from chaves k
    left join tempos t on t.chave = k.chave
    left join alertas a on a.chave = k.chave
    left join volume vo on vo.chave = k.chave
    left join eventos ev on ev.chave = k.chave
    left join resultado r on r.chave = k.chave
    left join profiles p on p.id::text = k.chave
    left join vendedores vd on vd.codigo = p.codigo_vendedor
  )
  select jsonb_agg(jsonb_build_object(
    'chave', chave, 'tipo', tipo, 'nome', nome,
    'respostas', coalesce(respostas, 0), 'no_prazo', coalesce(no_prazo, 0),
    'primeira_mediana', round(primeira_mediana::numeric, 1), 'tempo_medio', round(tempo_medio, 1),
    'maior_espera', round(maior_espera, 1), 'apos_alerta', round(apos_alerta, 1),
    'alertas', coalesce(alertas, 0), 'alertas_fila', coalesce(alertas_fila, 0), 'viraram_dia', coalesce(viraram_dia, 0),
    'mensagens', coalesce(mensagens, 0), 'audios', coalesce(audios, 0), 'fotos', coalesce(fotos, 0),
    'documentos', coalesce(documentos, 0), 'falhas', coalesce(falhas, 0), 'conversas', coalesce(conversas, 0),
    'conversas_vinculadas', coalesce(conversas_vinculadas, 0), 'clientes', coalesce(clientes, 0), 'assumidas', coalesce(assumidas, 0),
    'resolvidas', coalesce(resolvidas, 0), 'reabertas', coalesce(reabertas, 0), 'compraram', coalesce(compraram, 0),
    'valor', round(coalesce(valor, 0), 2), 'margem', round(coalesce(margem, 0), 2)
  ) order by tipo, nome) into v_linhas from linhas;

  select jsonb_agg(coalesce(q.n, 0) order by h.h) into v_horas
  from generate_series(0, 23) h(h)
  left join (
    select extract(hour from m.criado_em at time zone 'America/Fortaleza')::integer as hora, count(*) as n
    from chat_mensagens m join chat_conversas c on c.id = m.conversa_id and not c.nao_atendimento
    where m.direcao = 'recebida' and m.criado_em >= v_ini and m.criado_em < v_fim
    group by 1
  ) q on q.hora = h.h;

  return jsonb_build_object(
    'limite_min', cfg.alerta_min,
    'gravando_desde', (select min(inicio) from chat_esperas),
    'linhas', v_linhas, 'horas', v_horas
  );
end $$;

create or replace function chat_performance(p_ini date, p_fim date)
returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v_gestor boolean; d jsonb;
begin
  select p.role = 'gestor' into v_gestor from profiles p where p.id = auth.uid();
  if v_gestor is null then raise exception 'Usuário sem perfil.'; end if;
  d := chat_performance_dados(p_ini, p_fim);
  if v_gestor then return d; end if;
  return jsonb_set(d, '{linhas}', coalesce((
    select jsonb_agg(l) from jsonb_array_elements(d->'linhas') l
    where l->>'tipo' = 'loja' or l->>'chave' = auth.uid()::text
  ), '[]'::jsonb));
end $$;

-- ---------- RESUMO DAS 22:20 (WhatsApp interno da equipe) ----------
create or replace function chat_fmt_min(p numeric)
returns text language sql immutable as $$
  select case
    when p is null then '—'
    when p < 1 then 'menos de 1 min'
    when p < 60 then replace(trim(to_char(round(p, case when p < 10 then 1 else 0 end), case when p < 10 then 'FM990.0' else 'FM990' end)), '.', ',') || ' min'
    else floor(p / 60)::integer || 'h' || lpad((round(p)::integer % 60)::text, 2, '0')
  end
$$;

create or replace function chat_qtd(p text, p_um text, p_varios text)
returns text language sql immutable as $$ select p || ' ' || case when p = '1' then p_um else p_varios end $$;

-- Texto pronto, ou null se o chat não teve movimento no dia.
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
    || ' · ' || round(100.0 * (x->>'no_prazo')::integer / (x->>'respostas')::integer) || '% em até ' || (d->>'limite_min') || ' min'
    || ' · 1ª ' || chat_fmt_min((x->>'primeira_mediana')::numeric)
    || case when (x->>'resolvidas')::integer > 0 then ' · ' || chat_qtd(x->>'resolvidas', 'resolvida', 'resolvidas') else '' end
    || case when (x->>'alertas')::integer > 0 then ' · ⏰ ' || (x->>'alertas') else '' end,
    E'\n' order by (x->>'no_prazo')::numeric / (x->>'respostas')::integer desc, (x->>'respostas')::integer desc
  ) into v_pessoas
  from jsonb_array_elements(d->'linhas') x
  where x->>'tipo' = 'pessoa' and (x->>'respostas')::integer > 0;
  if v_pessoas is not null then v_texto := v_texto || E'\n\n' || v_pessoas; end if;

  select x into v_celular from jsonb_array_elements(d->'linhas') x where x->>'tipo' = 'celular';
  if (v_celular->>'respostas')::integer > 0 then
    v_texto := v_texto || E'\n📱 Pelo celular da loja (sem autor): ' || (v_celular->>'respostas');
  end if;
  return v_texto;
end $$;

create index if not exists idx_chat_mensagens_criado on chat_mensagens (criado_em);

-- ---------- PERMISSÕES ----------
revoke execute on function chat_definir_plantao(boolean), chat_alertas_espera(), chat_performance(date, date),
  chat_performance_dados(date, date), chat_resumo_dia(date), chat_fmt_min(numeric), chat_qtd(text, text, text)
from public, anon, authenticated;
grant execute on function chat_definir_plantao(boolean), chat_performance(date, date) to authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select * from chat_horario order by dia;   -- 7:30-22h; domingo até 21h
