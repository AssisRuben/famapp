-- Pendências (02/11/2026): todos continuam VENDO a lista inteira (o
-- cliente pode chegar e ser atendido por outro vendedor, que precisa
-- achar a reserva), mas:
--   - cada um só registra pendência no PRÓPRIO nome (registrado_por =
--     quem está logado — antes o banco aceitava qualquer uuid);
--   - só quem registrou, ou o gestor, dá baixa.
-- vw_pendencias passa a expor registrado_por pro app esconder o botão.
-- Idempotente.

drop policy if exists "pendencias: autenticados inserem" on pendencias;
create policy "pendencias: autenticados inserem"
on pendencias for insert
with check (
  registrado_por = auth.uid()
  and exists (select 1 from profiles p where p.id = auth.uid())
);

drop policy if exists "pendencias: autenticados atualizam" on pendencias;
drop policy if exists "pendencias: dono ou gestor atualiza" on pendencias;
create policy "pendencias: dono ou gestor atualiza"
on pendencias for update
using (
  registrado_por = auth.uid()
  or exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor')
)
with check (
  registrado_por = auth.uid()
  or exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor')
);

create or replace view vw_pendencias as
select
  p.id,
  p.nome_cliente,
  p.produtos,
  p.foto_url,
  p.data,
  p.baixada,
  p.baixada_em,
  coalesce(vd.nome, 'Gestor(a) da Farmácia') as nome_registrado_por,
  p.registrado_por
from pendencias p
left join profiles perfil_registro on perfil_registro.id = p.registrado_por
left join vendedores vd on vd.codigo = perfil_registro.codigo_vendedor;
