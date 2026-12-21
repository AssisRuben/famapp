-- ============================================================
-- DIAGNÓSTICO — "não temos" no Chat WhatsApp (21/12/2026)
-- Só leitura. Rodar no SQL Editor.
--
-- Lista cada mensagem da loja que parece dizer que falta um produto,
-- com o contexto da conversa (até 6 mensagens antes, em 3 h, e 3 depois,
-- em 2 h), para ler e classificar à mão:
--   alt ...... o vendedor já ofereceu outra opção
--   enc ...... ofereceu encomenda
--   sem ...... não ofereceu nada
-- A busca por frase pega também falsos positivos ("não tem taxa",
-- "não tem problema", "ainda não chegou" de entrega). A lista abaixo
-- tira os mais comuns, mas a leitura é que decide.
--
-- Medição de 21/12 (30/11 a 20/12): 186 mensagens, 127 situações reais,
-- 67 com alternativa, 3 com encomenda, 57 sem nada. Fecharam 43% das
-- com alternativa e 19% das sem (venda no Trier em 48 h OU pedido no chat).
--
-- Ajuste o período em "desde".
-- ============================================================
with params as (select timestamptz '2026-11-30 00:00-03' as desde),
msgs as (
  select m.id, m.conversa_id, m.criado_em, m.direcao, m.autor,
    coalesce(case when m.tipo = 'audio' then t.texto end, m.texto, '[' || m.tipo || ']') as txt
  from chat_mensagens m
  join chat_conversas c on c.id = m.conversa_id and not c.nao_atendimento
  left join chat_transcricoes t on t.mensagem_id = m.id and t.status = 'feita'
  where m.apagada_em is null and m.status is distinct from 'falhou'
    and m.criado_em >= (select desde from params) - interval '3 hours'
),
cand as (
  select * from msgs
  where direcao = 'enviada'
    and criado_em >= (select desde from params)
    and lower(txt) ~ '(n[aã]o) (temos|tem|tenho|trabalhamos|estamos com|estou com)|acabou|em falta|esgot|zerad|sem estoque|faltando|n[aã]o chegou|n[aã]o veio'
    and lower(txt) !~ 'n[aã]o tem (taxa|problema|como|risco|desconto)|taxa de entrega|entregador|n[aã]o lidas'
)
select
  c.id,
  c.conversa_id,
  to_char(c.criado_em at time zone 'America/Fortaleza', 'DD/MM HH24:MI') as quando,
  case when c.autor is null then 'celular' else coalesce(vd.nome, 'app') end as quem,
  string_agg(
    case when x.id = c.id then '>>' else '' end
      || case x.direcao when 'recebida' then 'C: ' else 'L: ' end
      || left(regexp_replace(x.txt, '\s+', ' ', 'g'), 140),
    ' | ' order by x.criado_em) as contexto
from cand c
left join profiles p on p.id = c.autor
left join vendedores vd on vd.codigo = p.codigo_vendedor
join lateral (
  (select * from msgs y where y.conversa_id = c.conversa_id and y.criado_em <= c.criado_em
     and y.criado_em > c.criado_em - interval '3 hours' order by y.criado_em desc limit 6)
  union all
  (select * from msgs y where y.conversa_id = c.conversa_id and y.criado_em > c.criado_em
     and y.criado_em < c.criado_em + interval '2 hours' order by y.criado_em limit 3)
) x on true
group by c.id, c.conversa_id, c.criado_em, c.autor, vd.nome
order by c.criado_em;
