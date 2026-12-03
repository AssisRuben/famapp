-- ============================================================
-- CHAT WHATSAPP — distribuição das conversas entre os vendedores
-- (02/12/2026). Idempotente. Rodar DEPOIS de migracao_chat_performance.sql.
--
-- Decisões do usuário (02/12/2026):
--  * Quem está "Estou em atendimento" (chat_plantao) e é VENDEDOR recebe
--    conversas. Gestor fica fora da distribuição.
--  * A vez: quem tem menos clientes esperando resposta; no empate, quem
--    recebeu há mais tempo (rodízio).
--  * Cliente que volta: fica com o último vendedor dele, se estiver ativo.
--  * O dono não respondeu em chat_config.repasse_min (3) minutos: passa
--    para o próximo ativo que ainda não teve essa espera. Quando todos já
--    tiveram, fica com o último e seguem os alertas de 5 e 10 min.
--  * Vendedor desligou "Estou em atendimento" ou saiu do app: as conversas
--    em andamento dele (esperando resposta ou com mensagem hoje) vão para
--    os outros ativos; sem ninguém ativo, voltam para a fila.
--  * Todos continuam vendo e respondendo tudo (o app abre em "Minhas").
--
-- O repasse de 3 min roda no workflow de alertas, que já é chamado a cada
-- minuto (chat_alertas_espera): não há workflow novo nem mudança no n8n.
-- O push de "conversa nova para você" sai direto do banco (pg_net) para
-- o Expo, na hora.
--
-- Para desligar a distribuição sem desfazer nada:
--   update chat_config set distribuir = false where id = 1;
-- Para mudar o tempo do repasse (null = sem repasse):
--   update chat_config set repasse_min = 5 where id = 1;
-- ============================================================

do $$
begin
  if to_regclass('public.chat_plantao') is null then
    raise exception 'Rode antes migracao_chat_performance.sql.';
  end if;
end $$;

-- ---------- CONFIGURAÇÃO ----------
alter table chat_config add column if not exists distribuir boolean not null default true;
alter table chat_config add column if not exists repasse_min integer default 3;
alter table chat_config drop constraint if exists chat_config_repasse_min_check;
alter table chat_config add constraint chat_config_repasse_min_check check (repasse_min is null or repasse_min >= 1);

-- ---------- COLUNAS ----------
-- quando o dono atual recebeu a conversa (conta os 3 min do repasse)
alter table chat_conversas add column if not exists atribuida_em timestamptz;
-- último dono; sobrevive ao "Resolver" (cliente que volta)
alter table chat_conversas add column if not exists ultimo_responsavel uuid references auth.users(id) on delete set null;
update chat_conversas set ultimo_responsavel = responsavel, atribuida_em = coalesce(atribuida_em, now())
where responsavel is not null and ultimo_responsavel is null;

-- quando o vendedor recebeu a última conversa (desempate do rodízio)
alter table chat_plantao add column if not exists recebeu_em timestamptz;

-- de quem saiu a conversa (distribuição e repasse)
alter table chat_eventos add column if not exists anterior uuid references auth.users(id) on delete set null;
alter table chat_eventos drop constraint if exists chat_eventos_tipo_check;
alter table chat_eventos add constraint chat_eventos_tipo_check
  check (tipo in ('assumiu', 'devolveu', 'resolveu', 'reabriu', 'distribuiu', 'repassou'));

-- ---------- DONO: carimbo de quando e de quem ----------
create or replace function chat_trg_dono()
returns trigger language plpgsql as $$
begin
  if new.responsavel is distinct from old.responsavel then
    new.atribuida_em := case when new.responsavel is not null then clock_timestamp() end;
    if new.responsavel is not null then new.ultimo_responsavel := new.responsavel; end if;
  end if;
  return new;
end $$;

drop trigger if exists chat_dono on chat_conversas;
create trigger chat_dono before update of responsavel on chat_conversas
for each row execute function chat_trg_dono();

-- ---------- HISTÓRICO (substitui a versão de migracao_chat_alertas.sql) ----------
-- Mudança automática de dono grava 'distribuiu' ou 'repassou' (sem
-- usuário): não conta como "assumida" de ninguém na performance.
create or replace function chat_trg_evento()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare v_motivo text := nullif(current_setting('chat.motivo', true), '');
begin
  if new.situacao is distinct from old.situacao then
    insert into chat_eventos (conversa_id, tipo, usuario, responsavel)
    values (new.id, case when new.situacao = 'resolvida' then 'resolveu' else 'reabriu' end, auth.uid(), old.responsavel);
  end if;
  if new.responsavel is distinct from old.responsavel and new.situacao = 'aberta' then
    if v_motivo in ('distribuiu', 'repassou') and new.responsavel is not null then
      insert into chat_eventos (conversa_id, tipo, usuario, responsavel, anterior)
      values (new.id, v_motivo, null, new.responsavel, old.responsavel);
    else
      insert into chat_eventos (conversa_id, tipo, usuario, responsavel, anterior)
      values (new.id, case when new.responsavel is null then 'devolveu' else 'assumiu' end, auth.uid(),
              coalesce(new.responsavel, old.responsavel), old.responsavel);
    end if;
  end if;
  return null;
end $$;

-- ---------- APOIO ----------

-- Vendedor com "Estou em atendimento" ligado.
create or replace function chat_em_atendimento(p_usuario uuid)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select p_usuario is not null and exists (
    select 1 from chat_plantao pl join profiles p on p.id = pl.usuario
    where pl.usuario = p_usuario and pl.ate > now() and p.role = 'vendedor'
  )
$$;

-- A vez: menos clientes esperando resposta; no empate, quem recebeu há
-- mais tempo (quem acabou de entrar vem primeiro).
create or replace function chat_proximo_vendedor(p_excluir uuid[] default '{}')
returns uuid language sql stable security definer set search_path = public, pg_temp as $$
  select pl.usuario
  from chat_plantao pl
  join profiles p on p.id = pl.usuario and p.role = 'vendedor'
  where pl.ate > now() and not (pl.usuario = any (coalesce(p_excluir, '{}'::uuid[])))
  order by (
      select count(*) from chat_conversas c
      where c.responsavel = pl.usuario and c.situacao = 'aberta'
        and c.esperando_desde is not null and not c.nao_atendimento
    ),
    pl.recebeu_em nulls first, pl.usuario
  limit 1
$$;

create or replace function chat_nome_push(p_conversa bigint)
returns text language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(nullif(initcap(lower(array_to_string((string_to_array(btrim(cl.nome), ' '))[1:2], ' '))), ''),
                  nullif(c.nome_whatsapp, ''), 'Um cliente')
  from chat_conversas c left join clientes cl on cl.codigo = c.codigo_cliente
  where c.id = p_conversa
$$;

-- Push direto para o Expo (mesmo formato do workflow de alertas). Sai
-- depois do commit; falha nunca derruba a distribuição.
create or replace function chat_push(p_usuario uuid, p_titulo text, p_corpo text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_token text;
begin
  select expo_push_token into v_token from profiles where id = p_usuario;
  if v_token is null then return; end if;
  perform net.http_post(
    url := 'https://exp.host/--/api/v2/push/send',
    body := jsonb_build_object('to', v_token, 'title', p_titulo, 'body', p_corpo, 'sound', 'default', 'priority', 'high'),
    headers := jsonb_build_object('Content-Type', 'application/json'),
    timeout_milliseconds := 5000
  );
exception when others then
  raise warning 'chat_push: %', sqlerrm;
end $$;

-- [{usuario, conversa, motivo}] -> um push por vendedor.
create or replace function chat_avisar_donos(p jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare r record;
begin
  for r in
    select (x->>'usuario')::uuid as usuario, count(*) as total,
      min(chat_nome_push((x->>'conversa')::bigint)) as nome,
      bool_and(x->>'motivo' = 'repassou') as repasse
    from jsonb_array_elements(coalesce(p, '[]'::jsonb)) x
    group by 1
  loop
    perform chat_push(
      r.usuario,
      case when r.total > 1 then r.total || ' conversas passaram para você'
           when r.repasse then 'Passou para você: ' || r.nome
           else 'Nova conversa: ' || r.nome end,
      case when r.repasse then 'Ninguém respondeu ainda. Responda no Chat WhatsApp.'
           else 'Responda no Chat WhatsApp.' end
    );
  end loop;
end $$;

-- Troca o dono, marcando o motivo para o histórico. true = trocou.
create or replace function chat_passar(p_conversa bigint, p_para uuid, p_motivo text)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare n integer;
begin
  perform set_config('chat.motivo', p_motivo, true);
  update chat_conversas set responsavel = p_para where id = p_conversa and responsavel is distinct from p_para;
  get diagnostics n = row_count;
  perform set_config('chat.motivo', '', true);
  if n > 0 and p_para is not null then
    update chat_plantao set recebeu_em = clock_timestamp() where usuario = p_para;
  end if;
  return n > 0;
end $$;

-- ---------- DISTRIBUIÇÃO ----------

-- Uma conversa (cliente acabou de escrever). Mantém o dono se ele for
-- gestor ou estiver ativo; senão o último vendedor do cliente, se ativo;
-- senão a vez. Ninguém ativo: fica como está.
create or replace function chat_distribuir_conversa(p_conversa bigint)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_para uuid; v_motivo text;
begin
  if not coalesce((select distribuir from chat_config where id = 1), false) then return null; end if;
  select * into c from chat_conversas where id = p_conversa for update;
  if c.id is null or c.situacao <> 'aberta' or c.nao_atendimento then return null; end if;
  if c.responsavel is not null and (
    chat_em_atendimento(c.responsavel)
    or not exists (select 1 from profiles p where p.id = c.responsavel and p.role = 'vendedor')
  ) then
    return null;
  end if;

  if chat_em_atendimento(c.ultimo_responsavel) then
    v_para := c.ultimo_responsavel;
  else
    v_para := chat_proximo_vendedor(array_remove(array[c.responsavel], null));
  end if;
  if v_para is null then return null; end if;

  v_motivo := 'distribuiu';
  if chat_passar(c.id, v_para, v_motivo) then
    perform chat_avisar_donos(jsonb_build_array(jsonb_build_object('usuario', v_para, 'conversa', c.id, 'motivo', v_motivo)));
  end if;
  return v_para;
end $$;

-- Todas as que esperam resposta e precisam de dono, mais o repasse de
-- 3 min. Chamada a cada minuto (alertas) e quando alguém liga o botão.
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
          or (cfg.repasse_min is not null
              and clock_timestamp() - greatest(c.atribuida_em, c.esperando_desde) >= make_interval(mins => cfg.repasse_min))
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

-- Vendedor saiu: as conversas em andamento dele vão para os ativos;
-- sem ninguém, voltam para a fila. As antigas paradas ficam com ele e
-- mudam de dono quando o cliente escrever de novo.
create or replace function chat_redistribuir_de(p_usuario uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; v_para uuid; v_avisos jsonb := '[]'::jsonb;
  v_hoje date := (now() at time zone 'America/Fortaleza')::date;
begin
  if not coalesce((select distribuir from chat_config where id = 1), false) then return; end if;
  if not exists (select 1 from profiles where id = p_usuario and role = 'vendedor') then return; end if;
  perform chat_travar();
  for r in
    select id from chat_conversas
    where responsavel = p_usuario and situacao = 'aberta' and not nao_atendimento
      and (esperando_desde is not null or (ultima_msg_em at time zone 'America/Fortaleza')::date = v_hoje)
    order by esperando_desde nulls last, ultima_msg_em
  loop
    v_para := chat_proximo_vendedor(array[p_usuario]);
    if v_para is null then
      update chat_conversas set responsavel = null where id = r.id;
    elsif chat_passar(r.id, v_para, 'distribuiu') then
      v_avisos := v_avisos || jsonb_build_object('usuario', v_para, 'conversa', r.id, 'motivo', 'distribuiu');
    end if;
  end loop;
  perform chat_avisar_donos(v_avisos);
end $$;

-- ---------- LADO DO APP ----------

-- "Estou em atendimento": ligar puxa a fila; desligar passa as conversas.
create or replace function chat_definir_plantao(p_ativo boolean)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_ate timestamptz; v_agora timestamp := now() at time zone 'America/Fortaleza';
begin
  if not chat_pode_ver() then raise exception 'Usuário sem perfil.'; end if;
  if not p_ativo then
    delete from chat_plantao where usuario = auth.uid();
    perform chat_redistribuir_de(auth.uid());
    return;
  end if;
  select (v_agora::date + h.fecha) at time zone 'America/Fortaleza' into v_ate
  from chat_horario h where h.dia = extract(dow from v_agora)::integer;
  -- fora do horário (ou dia fechado): vale por 4 h
  if v_ate is null or v_ate <= now() then v_ate := now() + interval '4 hours'; end if;
  insert into chat_plantao (usuario, ate) values (auth.uid(), v_ate)
  on conflict (usuario) do update set ate = excluded.ate;
  perform chat_distribuir_pendentes();
end $$;

-- "Passar adiante": vai para o próximo ativo (nem quem tocou, nem o dono);
-- sem ninguém ativo, fica na fila.
create or replace function chat_liberar(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_para uuid;
begin
  c := chat_conversa_visivel(p_conversa);
  perform chat_travar();
  if c.situacao = 'aberta' and not c.nao_atendimento
     and coalesce((select distribuir from chat_config where id = 1), false) then
    v_para := chat_proximo_vendedor(array_remove(array[auth.uid(), c.responsavel], null));
  end if;
  if v_para is null then
    update chat_conversas set responsavel = null where id = c.id;
  elsif chat_passar(c.id, v_para, 'distribuiu') then
    perform chat_avisar_donos(jsonb_build_array(jsonb_build_object('usuario', v_para, 'conversa', c.id, 'motivo', 'distribuiu')));
  end if;
end $$;

-- ---------- LADO DO n8n ----------

-- Igual à de migracao_chat_midia.sql, mais a distribuição ao chegar
-- mensagem do cliente.
create or replace function chat_processar_eventos(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  e jsonb; cfg chat_config; v_jid text; v_lid text; v_ids bigint[]; v_conv bigint;
  v_ts timestamptz; v_wa text; v_mim boolean; v_tipo text; v_texto text; v_msg bigint; n integer := 0;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  if cfg.instancia is null then return 0; end if;

  for e in select * from jsonb_array_elements(p) loop
    if e->>'instancia' is distinct from cfg.instancia then continue; end if;

    if e->>'evento' = 'conexao' then
      perform chat_registrar_conexao(e->>'estado');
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
    from chat_conversas where jid = v_jid or lid = v_lid;
    v_conv := v_ids[1];

    if v_conv is null then
      -- Quem abre conversa é o cliente: mensagem que partiu do celular
      -- da loja pra alguém que nunca escreveu não entra no chat.
      if v_mim then continue; end if;
      insert into chat_conversas (jid, lid, telefone) values (v_jid, v_lid, split_part(v_jid, '@', 1))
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

    -- midia_segundos (02/12/2026): duração que o WhatsApp manda no áudio
    -- (audioMessage.seconds, campo "segundos" do Receber); sem ele, o
    -- balão mostrava 0:00 até tocar.
    insert into chat_mensagens (conversa_id, direcao, tipo, texto, wa_id, status, criado_em, midia_status, midia_segundos)
    values (v_conv, case when v_mim then 'enviada' else 'recebida' end, v_tipo, v_texto, v_wa,
            case when v_mim then 'enviada' else 'recebida' end, v_ts,
            case when chat_tem_midia(v_tipo) then 'pendente' end,
            case when v_tipo = 'audio' and e->>'segundos' ~ '^\d{1,6}$'
                 then greatest(1, least((e->>'segundos')::integer, 3600)) end);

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

-- Igual à de migracao_chat_performance.sql, mais o repasse de 3 min no
-- começo (roda também com a loja fechada, se houver alguém ativo).
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; v_tem_plantao boolean;
begin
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

-- ---------- PERFORMANCE (substitui a de migracao_chat_performance.sql) ----------
-- Novo: recebidas (na distribuição ou no repasse) e repassadas (saíram da
-- pessoa porque ela não respondeu no prazo).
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
  -- ---- distribuição automática
  dist as (
    select e.* from chat_eventos e join conv on conv.id = e.conversa_id
    where e.criado_em >= v_ini and e.criado_em < v_fim and e.tipo in ('distribuiu', 'repassou')
  ),
  recebeu as (
    select case when grouping(responsavel) = 1 then 'loja' else responsavel::text end as chave,
      count(*) as recebidas
    from dist where responsavel is not null group by grouping sets ((responsavel), ())
  ),
  repassou as (
    select case when grouping(anterior) = 1 then 'loja' else anterior::text end as chave,
      count(*) as repassadas
    from dist where tipo = 'repassou' and anterior is not null group by grouping sets ((anterior), ())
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
    union select chave from alertas where chave <> 'fila' union select chave from resultado
    union select chave from recebeu union select chave from repassou union select 'loja'
  ),
  linhas as (
    select k.chave,
      case k.chave when 'loja' then 'loja' when 'celular' then 'celular' else 'pessoa' end as tipo,
      case k.chave when 'loja' then 'Loja' when 'celular' then 'Celular da loja'
        else coalesce(vd.nome, 'Gestor(a) da Farmácia') end as nome,
      t.respostas, t.primeira_mediana, t.tempo_medio, t.no_prazo, t.maior_espera, t.apos_alerta,
      a.alertas, a.alertas_fila, a.viraram_dia,
      vo.mensagens, vo.audios, vo.fotos, vo.documentos, vo.falhas, vo.conversas, vo.conversas_vinculadas, vo.clientes,
      ev.assumidas, ev.resolvidas, ev.reabertas, r.compraram, r.valor, r.margem,
      rb.recebidas, rp.repassadas
    from chaves k
    left join tempos t on t.chave = k.chave
    left join alertas a on a.chave = k.chave
    left join volume vo on vo.chave = k.chave
    left join eventos ev on ev.chave = k.chave
    left join resultado r on r.chave = k.chave
    left join recebeu rb on rb.chave = k.chave
    left join repassou rp on rp.chave = k.chave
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
    'valor', round(coalesce(valor, 0), 2), 'margem', round(coalesce(margem, 0), 2),
    'recebidas', coalesce(recebidas, 0), 'repassadas', coalesce(repassadas, 0)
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
    'repasse_min', cfg.repasse_min,
    'gravando_desde', (select min(inicio) from chat_esperas),
    'linhas', v_linhas, 'horas', v_horas
  );
end $$;

-- ---------- RESUMO DAS 22:20 (substitui a de migracao_chat_performance.sql) ----------
-- Novo: linha da distribuição na loja e "↪️ N repassadas" por vendedor;
-- vendedor que só recebeu e não respondeu também aparece.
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
           then ' · ' || chat_qtd(l->>'repassadas', 'repassada', 'repassadas') || ' sem resposta em ' || coalesce(d->>'repasse_min', '?') || ' min'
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

-- ---------- PERMISSÕES ----------
-- Nenhuma função nova é chamada pelo app; chat_definir_plantao e
-- chat_liberar mantêm o acesso que já tinham (create or replace preserva).
revoke execute on function chat_trg_dono(), chat_em_atendimento(uuid), chat_proximo_vendedor(uuid[]),
  chat_nome_push(bigint), chat_push(uuid, text, text), chat_avisar_donos(jsonb), chat_passar(bigint, uuid, text),
  chat_distribuir_conversa(bigint), chat_distribuir_pendentes(), chat_redistribuir_de(uuid)
from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- AGORA: distribui o que já está esperando ----------
select chat_distribuir_pendentes();

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- quem está recebendo:
-- select pl.usuario, coalesce(vd.nome, 'gestor') as nome, pl.ate, pl.recebeu_em
-- from chat_plantao pl join profiles p on p.id = pl.usuario left join vendedores vd on vd.codigo = p.codigo_vendedor
-- where pl.ate > now();
-- últimas trocas de dono:
-- select * from chat_eventos where tipo in ('distribuiu', 'repassou') order by id desc limit 20;
-- push que saiu do banco (status 200 = o Expo aceitou):
-- select id, status_code, left(content::text, 200) from net._http_response order by created desc limit 5;
