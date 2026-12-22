-- ============================================================
-- Chat WhatsApp: dois números na mesma caixa (22/12/2026)
-- ============================================================
-- Até aqui o chat tinha UMA instância (chat_config.instancia) e
-- descartava evento de qualquer outra. Agora:
--
--  * chat_instancias lista os números ligados ao chat. "ativa = false"
--    = os eventos daquele número são ignorados (é o interruptor).
--  * Cada conversa pertence a um número (chat_conversas.instancia). O
--    mesmo cliente escrevendo nos dois números vira DUAS conversas, e a
--    resposta sempre sai pelo número em que ele escreveu.
--  * As funções que entregam trabalho ao n8n (reivindicar_*) mandam a
--    instância em cada item. O campo de cima ("instancia") continua
--    sendo o número principal, para o n8n antigo não quebrar.
--  * Vigia: cada número tem o seu estado de conexão e o seu alerta.
--    chat_config.conexao continua espelhando o número principal.
--  * vw_chat_conversas ganha "instancia" e "numero" (o rótulo, só
--    quando há mais de um número ativo: com um só, o app não mostra nada).
--
-- Distribuição, plantão, alertas, cobrança e relatórios não mudam: a
-- equipe é a mesma para os dois números.
--
-- ORDEM PARA LIGAR O SEGUNDO NÚMERO:
--  1. Rodar este arquivo no SQL Editor do Supabase. O segundo número
--     entra DESLIGADO: o n8n atual continua funcionando como antes.
--  2. n8n: importar Enviar, Mídia e Editar/apagar novos. Os nós
--     "Separar ..." passam a usar a instância de cada item
--     ("{ instancia: r.instancia, ...i }"); sem isso a resposta a um
--     cliente do segundo número sairia pelo número principal. A vigia
--     passa a olhar cada número.
--  3. Ligar o webhook da instância nova (workflow "Ligar webhook").
--  4. update chat_instancias set ativa = true where nome = 'Farmacia Caixa';
-- Não ligue (passo 4) antes do passo 2.
--
-- Para desligar o segundo número de novo:
--   update chat_instancias set ativa = false where nome = 'Farmacia Caixa';
-- Para mudar o rótulo que aparece no app:
--   update chat_instancias set rotulo = 'Entregas' where nome = 'Farmacia Caixa';
-- ============================================================

begin;

-- ---------- NÚMEROS ----------

create table if not exists chat_instancias (
  -- nome da instância na Evolution (é o que vem em body.instance)
  nome text primary key,
  -- como aparece no app: "Principal", "Caixa"
  rotulo text not null,
  -- o de chat_config.instancia; usado por quem ainda não sabe de dois números
  principal boolean not null default false,
  ativa boolean not null default true,
  conexao text not null default 'desconhecida',
  conexao_em timestamptz,
  fora_desde timestamptz,
  alerta_enviado_em timestamptz,
  criado_em timestamptz not null default now()
);
create unique index if not exists uq_chat_instancias_principal on chat_instancias (principal) where principal;

alter table chat_instancias enable row level security;
revoke all on chat_instancias from anon;
revoke insert, update, delete, truncate on chat_instancias from authenticated;
grant select on chat_instancias to authenticated;
drop policy if exists "chat_instancias: autenticados leem" on chat_instancias;
create policy "chat_instancias: autenticados leem"
on chat_instancias for select
using (exists (select 1 from profiles p where p.id = auth.uid()));

insert into chat_instancias (nome, rotulo, principal, ativa, conexao, conexao_em, fora_desde, alerta_enviado_em)
select instancia, 'Principal', true, true, conexao, conexao_em, fora_desde, alerta_enviado_em
from chat_config where id = 1 and instancia is not null
on conflict (nome) do nothing;

-- Entra DESLIGADO: liga no passo 4, depois do n8n e do webhook.
insert into chat_instancias (nome, rotulo, ativa) values ('Farmacia Caixa', 'Caixa', false)
on conflict (nome) do nothing;

-- ---------- CONVERSA PERTENCE A UM NÚMERO ----------

alter table chat_conversas add column if not exists instancia text;
update chat_conversas set instancia = (select instancia from chat_config where id = 1) where instancia is null;
alter table chat_conversas alter column instancia set not null;

alter table chat_conversas drop constraint if exists chat_conversas_instancia_fkey;
alter table chat_conversas add constraint chat_conversas_instancia_fkey
  foreign key (instancia) references chat_instancias(nome) on update cascade;

-- O mesmo telefone pode ter uma conversa em cada número.
alter table chat_conversas drop constraint if exists chat_conversas_jid_key;
alter table chat_conversas drop constraint if exists chat_conversas_lid_key;
alter table chat_conversas drop constraint if exists chat_conversas_instancia_jid_key;
alter table chat_conversas drop constraint if exists chat_conversas_instancia_lid_key;
alter table chat_conversas add constraint chat_conversas_instancia_jid_key unique (instancia, jid);
alter table chat_conversas add constraint chat_conversas_instancia_lid_key unique (instancia, lid);

-- ---------- CONEXÃO POR NÚMERO ----------

-- Assinatura nova (com a instância): a antiga sai para não ficar ambígua.
drop function if exists chat_registrar_conexao(text);
create or replace function chat_registrar_conexao(p_estado text, p_instancia text default null)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_principal boolean;
begin
  update chat_instancias set
    conexao = coalesce(nullif(p_estado, ''), 'desconhecida'),
    conexao_em = now(),
    fora_desde = case when p_estado = 'open' then null else coalesce(fora_desde, now()) end,
    alerta_enviado_em = case when p_estado = 'open' then null else alerta_enviado_em end
  where nome = coalesce(p_instancia, (select nome from chat_instancias where principal))
  returning principal into v_principal;

  -- chat_config segue espelhando o principal (app antigo lê dali)
  if coalesce(v_principal, false) then
    update chat_config set
      conexao = coalesce(nullif(p_estado, ''), 'desconhecida'),
      conexao_em = now(),
      fora_desde = case when p_estado = 'open' then null else coalesce(fora_desde, now()) end,
      alerta_enviado_em = case when p_estado = 'open' then null else alerta_enviado_em end
    where id = 1;
  end if;
end $$;

-- Vigia (n8n, a cada 5 min, um número por vez). Sem p_instancia = o
-- principal, que é o que a vigia antiga manda.
drop function if exists chat_verificar_conexao(text);
create or replace function chat_verificar_conexao(p_estado text, p_instancia text default null)
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_nome text; v_rotulo text; v_varios boolean; v jsonb;
begin
  v_nome := coalesce(p_instancia, (select nome from chat_instancias where principal));
  perform chat_registrar_conexao(p_estado, v_nome);

  update chat_instancias set alerta_enviado_em = now()
  where nome = v_nome and ativa and fora_desde < now() - interval '5 minutes' and alerta_enviado_em is null
  returning rotulo into v_rotulo;

  if v_rotulo is not null then
    select jsonb_agg(distinct expo_push_token) into v
    from profiles where role = 'gestor' and expo_push_token is not null;
  end if;

  select count(*) > 1 into v_varios from chat_instancias where ativa;
  return jsonb_build_object(
    'tokens', coalesce(v, '[]'::jsonb),
    'titulo', case when v_varios then 'WhatsApp ' || coalesce(v_rotulo, '') || ' desconectado'
                   else 'WhatsApp da loja desconectado' end
  );
end $$;

-- ---------- RECEBER ----------
-- Igual à versão em produção de 22/12/2026, com a instância em três
-- pontos: o filtro (lista de ativas), a busca da conversa e o insert.

create or replace function chat_processar_eventos(p jsonb)
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  e jsonb; v_ativas text[]; v_inst text; v_jid text; v_lid text; v_ids bigint[]; v_conv bigint;
  v_ts timestamptz; v_wa text; v_mim boolean; v_tipo text; v_texto text; v_msg bigint; n integer := 0;
  v_resp text; v_resp_id bigint;
begin
  perform chat_travar();
  select array_agg(nome) into v_ativas from chat_instancias where ativa;
  if v_ativas is null then return 0; end if;

  for e in select * from jsonb_array_elements(p) loop
    v_inst := e->>'instancia';
    if v_inst is null or not (v_inst = any (v_ativas)) then continue; end if;

    if e->>'evento' = 'conexao' then
      perform chat_registrar_conexao(e->>'estado', v_inst);
      n := n + 1; continue;
    end if;

    v_wa := nullif(e->>'wa_id', '');
    if v_wa is null then continue; end if;

    if e->>'evento' = 'ack' then
      perform chat_aplicar_ack(v_wa, e->>'status');
      n := n + 1; continue;
    end if;
    if e->>'evento' is distinct from 'mensagem' then continue; end if;

    v_jid := nullif(e->>'jid', '');
    v_lid := nullif(e->>'lid', '');
    if v_jid is null and v_lid is null then continue; end if;
    if exists (select 1 from chat_mensagens where wa_id = v_wa) then continue; end if;

    v_mim := coalesce((e->>'de_mim')::boolean, false);
    v_tipo := coalesce(e->>'tipo', 'outro');
    v_texto := nullif(e->>'texto', '');
    v_ts := least(now(), coalesce(to_timestamp((e->>'ts')::double precision), now()));

    select array_agg(id order by (jid is not null) desc, id) into v_ids
    from chat_conversas where instancia = v_inst and (jid = v_jid or lid = v_lid);
    v_conv := v_ids[1];

    if v_conv is null then
      -- Quem abre conversa é o cliente: mensagem que partiu do celular
      -- da loja pra alguém que nunca escreveu não entra no chat.
      if v_mim then continue; end if;
      insert into chat_conversas (instancia, jid, lid, telefone) values (v_inst, v_jid, v_lid, split_part(v_jid, '@', 1))
      returning id into v_conv;
    else
      -- Mesma pessoa vista antes só por lid e só por telefone: junta.
      if array_length(v_ids, 1) > 1 then
        update chat_mensagens set conversa_id = v_conv where conversa_id = any (v_ids[2:]);
        update chat_acessos set conversa_id = v_conv where conversa_id = any (v_ids[2:]);
        update chat_conversas c set
          codigo_cliente = coalesce(c.codigo_cliente, o.codigo_cliente),
          vinculo_manual = c.vinculo_manual or o.vinculo_manual,
          responsavel = coalesce(c.responsavel, o.responsavel),
          nao_lidas = c.nao_lidas + o.nao_lidas,
          ultima_msg_cliente_em = greatest(c.ultima_msg_cliente_em, o.ultima_msg_cliente_em)
        from chat_conversas o where c.id = v_conv and o.id = v_ids[2];
        delete from chat_conversas where id = any (v_ids[2:]);
      end if;
      -- só se houver novidade: UPDATE à toa vira evento e recarga no app
      update chat_conversas set
        jid = coalesce(jid, v_jid), lid = coalesce(lid, v_lid),
        telefone = coalesce(telefone, split_part(v_jid, '@', 1))
      where id = v_conv
        and ((jid is null and v_jid is not null) or (lid is null and v_lid is not null)
             or (telefone is null and v_jid is not null));
    end if;

    v_msg := null;
    if v_mim then
      -- Eco do que o próprio app acabou de mandar, chegando antes da
      -- confirmação do n8n: casa em vez de duplicar o balão.
      select id into v_msg from chat_mensagens
      where conversa_id = v_conv and status = 'enviando' and wa_id is null
        and tipo = v_tipo and texto is not distinct from v_texto
      order by id limit 1;
    end if;

    if v_msg is not null then
      update chat_mensagens set wa_id = v_wa, status = 'enviada', status_em = now() where id = v_msg;
      n := n + 1; continue;
    end if;

    -- midia_segundos (02/12/2026): duração que o WhatsApp manda no áudio.
    -- Resposta em cima de outra mensagem (03/12/2026): acha a citada pelo
    -- wa_id; se não está no banco, guarda a prévia que o WhatsApp manda.
    v_resp := nullif(e->>'resposta_id', '');
    v_resp_id := null;
    if v_resp is not null then
      select id into v_resp_id from chat_mensagens where wa_id = v_resp and conversa_id = v_conv;
    end if;

    insert into chat_mensagens (conversa_id, direcao, tipo, texto, wa_id, status, criado_em, midia_status, midia_segundos,
                                resposta_de, resposta_previa, resposta_direcao)
    values (v_conv, case when v_mim then 'enviada' else 'recebida' end, v_tipo, v_texto, v_wa,
            case when v_mim then 'enviada' else 'recebida' end, v_ts,
            case when chat_tem_midia(v_tipo) then 'pendente' end,
            case when v_tipo = 'audio' and e->>'segundos' ~ '^\d{1,6}$'
                 then greatest(1, least((e->>'segundos')::integer, 3600)) end,
            v_resp_id,
            case when v_resp is not null and v_resp_id is null
                 then left(nullif(chat_rotulo(coalesce(nullif(e->>'resposta_tipo', ''), 'texto'), nullif(e->>'resposta_texto', '')), ''), 300) end,
            case when v_resp is not null and v_resp_id is null
                 then case when coalesce((e->>'resposta_do_cliente')::boolean, false) then 'recebida' else 'enviada' end end);

    update chat_conversas set
      nome_whatsapp = case when v_mim then nome_whatsapp else coalesce(nullif(e->>'nome', ''), nome_whatsapp) end,
      ultima_msg_cliente_em = case when v_mim then ultima_msg_cliente_em else greatest(ultima_msg_cliente_em, v_ts) end,
      situacao = case when v_mim then situacao else 'aberta' end,
      -- respondeu pelo celular da loja = já foi lido
      nao_lidas = case when v_mim then 0 else nao_lidas + 1 end,
      -- mensagem atrasada (reconexão) não toma o lugar da mais nova
      ultima_msg_em = greatest(ultima_msg_em, v_ts),
      ultima_msg_texto = case when ultima_msg_em is null or ultima_msg_em <= v_ts
        then left(chat_rotulo(v_tipo, v_texto), 160) else ultima_msg_texto end,
      ultima_msg_direcao = case when ultima_msg_em is null or ultima_msg_em <= v_ts
        then (case when v_mim then 'enviada' else 'recebida' end) else ultima_msg_direcao end
    where id = v_conv;

    if not v_mim then
      perform chat_vincular_automatico(v_conv);
      -- depois do vínculo: o push já sai com o nome do cadastro
      perform chat_distribuir_conversa(v_conv);
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- ENTREGAR TRABALHO AO N8N (instância em cada item) ----------

create or replace function chat_reivindicar_envios()
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;

  -- Parada há muito tempo (n8n fora): não manda resposta velha sozinho.
  update chat_mensagens set status = 'falhou', status_em = now(),
    erro = 'Não saiu em 30 minutos.'
  where status = 'pendente' and status_em < now() - interval '30 minutes';

  -- Saiu pra Evolution e não voltou: PODE ter chegado no cliente, então
  -- nunca reenvia sozinho.
  update chat_mensagens set status = 'falhou', status_em = now(),
    erro = 'Sem confirmação do WhatsApp. Confira no celular da loja antes de reenviar.'
  where status = 'enviando' and status_em < now() - interval '5 minutes';

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with alvo as (
    select x.id from (
      select distinct on (m.conversa_id) m.id
      from chat_mensagens m
      where m.status = 'pendente'
        and not exists (
          select 1 from chat_mensagens o where o.conversa_id = m.conversa_id and o.status = 'enviando'
        )
      order by m.conversa_id, m.id
    ) x order by x.id limit 5
  ), pegas as (
    update chat_mensagens m set status = 'enviando', status_em = now()
    from alvo, chat_conversas c
    where m.id = alvo.id and c.id = m.conversa_id
    returning m.id, c.instancia, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome, m.resposta_de
  )
  select jsonb_agg(jsonb_build_object('id', id, 'instancia', instancia, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome, 'resposta', chat_resposta_json(resposta_de)) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

create or replace function chat_reivindicar_textos()
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with proxima as (
    select distinct on (m.conversa_id) m.id, m.tipo
    from chat_mensagens m
    where m.status = 'pendente'
      and not exists (
        select 1 from chat_mensagens o where o.conversa_id = m.conversa_id and o.status = 'enviando'
      )
    order by m.conversa_id, m.id
  ), alvo as (
    select p.id from proxima p where p.tipo = 'texto' order by p.id limit 5
  ), pegas as (
    update chat_mensagens m set status = 'enviando', status_em = now()
    from alvo, chat_conversas c
    where m.id = alvo.id and c.id = m.conversa_id
    returning m.id, c.instancia, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome, m.resposta_de
  )
  select jsonb_agg(jsonb_build_object('id', id, 'instancia', instancia, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome, 'resposta', chat_resposta_json(resposta_de)) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

create or replace function chat_reivindicar_midias()
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  -- download que não voltou (n8n caiu no meio) conta como tentativa
  update chat_mensagens set midia_status = case when midia_tentativas >= 5 then 'falhou' else 'repetir' end, midia_em = now()
  where midia_status = 'baixando' and midia_em < now() - interval '5 minutes';

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  -- a mídia só pode ser baixada pelo número que a recebeu
  with alvo as (
    select id from chat_mensagens
    where wa_id is not null
      and (midia_status = 'pendente' or (midia_status = 'repetir' and midia_em < now() - interval '1 minute'))
    order by (midia_status = 'pendente') desc, id desc limit 3
  ), pegas as (
    update chat_mensagens m set midia_status = 'baixando', midia_em = now(), midia_tentativas = m.midia_tentativas + 1
    from alvo, chat_conversas c
    where m.id = alvo.id and c.id = m.conversa_id
    returning m.id, m.wa_id, m.conversa_id, c.instancia
  )
  select jsonb_agg(jsonb_build_object('id', id, 'wa_id', wa_id, 'conversa_id', conversa_id, 'instancia', instancia) order by id)
  into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

create or replace function chat_reivindicar_acoes()
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare cfg chat_config; v jsonb; r record;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;

  -- n8n fora: o WhatsApp só aceita editar até 15 min; não insiste.
  for r in select id from chat_acoes where status = 'pendente' and criado_em < now() - interval '3 minutes' loop
    perform chat_falhar_acao(r.id, 'O n8n não respondeu a tempo.');
  end loop;
  -- Foi para a Evolution e não voltou: pode ter chegado.
  for r in select id from chat_acoes where status = 'enviando' and status_em < now() - interval '2 minutes' loop
    perform chat_falhar_acao(r.id, 'Sem confirmação do WhatsApp. Confira no celular da loja.');
  end loop;

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with alvo as (
    select a.id from chat_acoes a where a.status = 'pendente' order by a.id limit 10
  ), pegas as (
    update chat_acoes a set status = 'enviando', status_em = now()
    from alvo, chat_mensagens m, chat_conversas c
    where a.id = alvo.id and m.id = a.mensagem_id and c.id = m.conversa_id
    returning a.id, a.acao, a.mensagem_id, c.instancia, coalesce(c.jid, c.lid) as numero, m.wa_id, a.texto_novo
  ), marcadas as (
    update chat_mensagens m set acao_status = 'enviando'
    from pegas where m.id = pegas.mensagem_id
  )
  select jsonb_agg(jsonb_build_object('id', id, 'acao', acao, 'instancia', instancia, 'numero', numero, 'wa_id', wa_id, 'texto', texto_novo)
                   order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- Só o n8n (service_role/postgres) chama estas. As duas recriadas
-- voltaram com a permissão padrão; as outras ficam como estavam.
revoke execute on function chat_registrar_conexao(text, text) from public, anon, authenticated;
revoke execute on function chat_verificar_conexao(text, text) from public, anon, authenticated;
grant execute on function chat_registrar_conexao(text, text) to service_role;
grant execute on function chat_verificar_conexao(text, text) to service_role;

-- ---------- VIEW DO APP ----------
-- Mesmas colunas de antes + instancia e numero no fim.

create or replace view vw_chat_conversas as
select c.id,
  c.telefone,
  c.nome_whatsapp,
  c.codigo_cliente,
  cl.nome as nome_cliente,
  c.responsavel,
  case when c.responsavel is not null then coalesce(vd.nome, 'Gestor(a) da Farmácia'::text) else null::text end as nome_responsavel,
  c.situacao,
  c.ultima_msg_em,
  c.ultima_msg_texto,
  c.ultima_msg_direcao,
  c.ultima_msg_cliente_em,
  c.nao_lidas,
  c.ultima_msg_cliente_em + make_interval(days => cfg.dias_resposta) as responder_ate,
  coalesce(c.ultima_msg_cliente_em >= (now() - make_interval(days => cfg.dias_resposta)), false) as pode_responder,
  c.nao_atendimento,
  c.esperando_desde,
  case when c.esperando_desde is not null then floor(chat_minutos_abertos(c.esperando_desde, now()))::integer else null::integer end as espera_min,
  coalesce(c.esperando_desde is not null and chat_loja_aberta()
           and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_min::numeric, false) as atrasada,
  c.instancia,
  -- rótulo só com mais de um número ativo
  case when (select count(*) from chat_instancias where ativa) > 1 then ci.rotulo end as numero
from chat_conversas c
cross join chat_config cfg
left join chat_instancias ci on ci.nome = c.instancia
left join clientes cl on cl.codigo = c.codigo_cliente
left join profiles pr on pr.id = c.responsavel
left join vendedores vd on vd.codigo = pr.codigo_vendedor
where chat_pode_ver();

commit;

-- ---------- CONFERIR ----------
-- select * from chat_instancias;
-- select instancia, count(*) from chat_conversas group by 1;
-- Testar o recebimento sem gravar nada (separa banco de n8n):
-- do $$ begin
--   raise notice '%', chat_processar_eventos('[{"evento":"conexao","instancia":"Farmacia Caixa","estado":"open"}]');
--   raise exception 'só teste';
-- end $$;
