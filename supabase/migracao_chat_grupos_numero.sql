-- ============================================================
-- Chat WhatsApp: cada número com o seu grupo de vendedores (22/12/2026)
-- ============================================================
-- Pré-requisito: migracao_chat_dois_numeros.sql.
--
-- Regra combinada com o gestor:
--  * WhatsApp Caixa: vai primeiro para Aline ou Simone (a com menos
--    conversas esperando). Nenhuma das duas em atendimento -> os outros.
--  * WhatsApp Principal: vai primeiro para os outros. Aline e Simone só
--    recebem do Principal se ninguém dos outros estiver em atendimento.
--  * Demorou para responder (repasse: 3 min no primeiro contato, 15 no
--    andamento): passa para o OUTRO lado. Conversa da Caixa com a Aline
--    -> vai para os outros; conversa do Principal com um dos outros ->
--    vai para Aline/Simone. Se do outro lado não houver ninguém em
--    atendimento, fica no mesmo lado, com quem ainda não teve a espera.
--  * Cliente que volta: continua com quem o atendeu da última vez, se
--    essa pessoa está em atendimento e é do grupo do número (ou se não há
--    ninguém do grupo em atendimento).
--
-- Grupos (chat_instancia_vendedores):
--  * número COM lista: o grupo é a lista.
--  * número SEM lista (o Principal): o grupo é quem não está em lista
--    nenhuma. Vendedor novo entra automaticamente no grupo do Principal.
--
-- Mudar o grupo da Caixa (sem mexer em mais nada):
--   insert into chat_instancia_vendedores (instancia, usuario)
--     select 'Farmacia Caixa', id from profiles where id = '<uuid>';
--   delete from chat_instancia_vendedores where instancia = 'Farmacia Caixa' and usuario = '<uuid>';
-- Voltar à regra antiga (todos iguais): delete from chat_instancia_vendedores;
--
-- RODAR JUNTO COM A ATIVAÇÃO DA CAIXA (fora do expediente): a regra do
-- Principal muda assim que este arquivo roda.
-- ============================================================

begin;

create table if not exists chat_instancia_vendedores (
  instancia text not null references chat_instancias(nome) on update cascade on delete cascade,
  usuario uuid not null references auth.users(id) on delete cascade,
  primary key (instancia, usuario)
);

alter table chat_instancia_vendedores enable row level security;
revoke all on chat_instancia_vendedores from anon;
revoke insert, update, delete, truncate on chat_instancia_vendedores from authenticated;
grant select on chat_instancia_vendedores to authenticated;
drop policy if exists "chat_instancia_vendedores: autenticados leem" on chat_instancia_vendedores;
create policy "chat_instancia_vendedores: autenticados leem"
on chat_instancia_vendedores for select
using (exists (select 1 from profiles p where p.id = auth.uid()));

insert into chat_instancia_vendedores (instancia, usuario)
select 'Farmacia Caixa', p.id from profiles p
where p.id in (
  'd8f5f6b1-0873-4d63-bb17-979894025767',  -- ALINE SOARES VICTOR (28)
  '51541cff-f4f3-41cd-b970-3ce576383a94'   -- SIMONE (4)
)
on conflict do nothing;

-- O vendedor é do grupo do número desta conversa?
create or replace function chat_do_grupo(p_conversa bigint, p_usuario uuid)
returns boolean
language sql stable security definer
set search_path = public, pg_temp
as $$
  select coalesce((
    select case
      when exists (select 1 from chat_instancia_vendedores g where g.instancia = c.instancia)
        then exists (select 1 from chat_instancia_vendedores g where g.instancia = c.instancia and g.usuario = p_usuario)
      else not exists (select 1 from chat_instancia_vendedores g where g.usuario = p_usuario)
    end
    from chat_conversas c where c.id = p_conversa
  ), true)
$$;

-- Próximo vendedor em atendimento. p_do_grupo = true: do grupo do
-- número primeiro; false: de fora do grupo primeiro (repasse). Dentro de
-- cada lado, como antes: menos conversas esperando, quem recebeu há mais
-- tempo. Sem p_conversa: sem preferência (regra antiga).
drop function if exists chat_proximo_vendedor(uuid[]);
create or replace function chat_proximo_vendedor(p_excluir uuid[] default '{}'::uuid[],
                                                 p_conversa bigint default null,
                                                 p_do_grupo boolean default true)
returns uuid
language sql stable security definer
set search_path = public, pg_temp
as $$
  select pl.usuario
  from chat_plantao pl
  join profiles p on p.id = pl.usuario and p.role = 'vendedor'
  where pl.ate > now() and not (pl.usuario = any (coalesce(p_excluir, '{}'::uuid[])))
  order by
    (p_conversa is not null and chat_do_grupo(p_conversa, pl.usuario) is distinct from p_do_grupo),
    (
      select count(*) from chat_conversas c
      where c.responsavel = pl.usuario and c.situacao = 'aberta'
        and c.esperando_desde is not null and not c.nao_atendimento
    ),
    pl.recebeu_em nulls first, pl.usuario
  limit 1
$$;

-- Dono para conversa nova, ou cujo dono saiu: grupo do número primeiro,
-- e quem já atendeu o cliente se ele está em atendimento e é do grupo
-- (ou se ninguém do grupo está).
create or replace function chat_escolher_dono(p_conversa bigint, p_excluir uuid[] default '{}'::uuid[])
returns uuid
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare v_ult uuid; v uuid;
begin
  select ultimo_responsavel into v_ult from chat_conversas where id = p_conversa;
  v := chat_proximo_vendedor(p_excluir, p_conversa, true);
  if chat_em_atendimento(v_ult)
     and not (v_ult = any (coalesce(p_excluir, '{}'::uuid[])))
     and (v is null or chat_do_grupo(p_conversa, v_ult) or not chat_do_grupo(p_conversa, v)) then
    v := v_ult;
  end if;
  return v;
end $$;

revoke execute on function chat_do_grupo(bigint, uuid) from public, anon, authenticated;
revoke execute on function chat_proximo_vendedor(uuid[], bigint, boolean) from public, anon, authenticated;
revoke execute on function chat_escolher_dono(bigint, uuid[]) from public, anon, authenticated;
grant execute on function chat_do_grupo(bigint, uuid) to service_role;
grant execute on function chat_proximo_vendedor(uuid[], bigint, boolean) to service_role;
grant execute on function chat_escolher_dono(bigint, uuid[]) to service_role;

-- ---------- QUEM USA (iguais às versões de produção de 22/12/2026,
-- só trocando a escolha do vendedor) ----------

create or replace function chat_distribuir_conversa(p_conversa bigint)
returns uuid
language plpgsql security definer
set search_path = public, pg_temp
as $$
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

  v_para := chat_escolher_dono(c.id, array_remove(array[c.responsavel], null));
  if v_para is null then return null; end if;

  v_motivo := 'distribuiu';
  if chat_passar(c.id, v_para, v_motivo) then
    perform chat_avisar_donos(jsonb_build_array(jsonb_build_object('usuario', v_para, 'conversa', c.id, 'motivo', v_motivo)));
  end if;
  return v_para;
end $$;

create or replace function chat_distribuir_pendentes()
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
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
      -- sem resposta no prazo: vai para quem ainda não teve esta espera,
      -- do OUTRO lado do grupo primeiro
      select array_agg(distinct x) into v_ja from (
        select e.responsavel as x from chat_eventos e
        where e.conversa_id = r.id and e.criado_em >= r.esperando_desde
          and e.tipo in ('distribuiu', 'repassou', 'assumiu')
        union all select r.responsavel
      ) s where x is not null;
      v_para := chat_proximo_vendedor(v_ja, r.id, not chat_do_grupo(r.id, r.responsavel));
      v_motivo := 'repassou';
    else
      -- fila, ou dono que saiu
      v_para := chat_escolher_dono(r.id, array_remove(array[r.responsavel], null));
      v_motivo := 'distribuiu';
    end if;
    continue when v_para is null;

    if chat_passar(r.id, v_para, v_motivo) then
      v_avisos := v_avisos || jsonb_build_object('usuario', v_para, 'conversa', r.id, 'motivo', v_motivo);
    end if;
  end loop;

  perform chat_avisar_donos(v_avisos);
end $$;

create or replace function chat_liberar(p_conversa bigint)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare c chat_conversas; v_para uuid;
begin
  c := chat_conversa_visivel(p_conversa);
  perform chat_travar();
  if c.situacao = 'aberta' and not c.nao_atendimento
     and coalesce((select distribuir from chat_config where id = 1), false) then
    v_para := chat_proximo_vendedor(array_remove(array[auth.uid(), c.responsavel], null), c.id, true);
  end if;
  if v_para is null then
    update chat_conversas set responsavel = null where id = c.id;
  elsif chat_passar(c.id, v_para, 'distribuiu') then
    perform chat_avisar_donos(jsonb_build_array(jsonb_build_object('usuario', v_para, 'conversa', c.id, 'motivo', 'distribuiu')));
  end if;
end $$;

create or replace function chat_redistribuir_de(p_usuario uuid)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $$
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
    v_para := chat_proximo_vendedor(array[p_usuario], r.id, true);
    if v_para is null then
      update chat_conversas set responsavel = null where id = r.id;
    elsif chat_passar(r.id, v_para, 'distribuiu') then
      v_avisos := v_avisos || jsonb_build_object('usuario', v_para, 'conversa', r.id, 'motivo', 'distribuiu');
    end if;
  end loop;
  perform chat_avisar_donos(v_avisos);
end $$;

commit;

-- ---------- CONFERIR ----------
-- Quem é de qual grupo (para uma conversa do Principal e uma da Caixa):
-- select vd.nome, chat_do_grupo((select id from chat_conversas where instancia = 'Farmacia Principal' limit 1), p.id) as principal
-- from profiles p left join vendedores vd on vd.codigo = p.codigo_vendedor where p.role = 'vendedor' order by 2 desc, 1;
