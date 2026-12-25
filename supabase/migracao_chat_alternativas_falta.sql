-- ============================================================
-- CHAT WHATSAPP — alternativa do estoque quando o vendedor vai dizer
-- "não temos" (21/12/2026). Idempotente: pode rodar de novo inteira.
--
-- Revisão de 21/12 à noite (os 3 "não temos" do dia):
--  * "Bummies" não achava "BUMMIS": palavra que não casa nada agora aceita
--    uma letra a mais, a menos ou trocada (passo 2b).
--  * "tala para dedo martelo" virou BRINQUEDO RATO COM MARTELO: produto
--    achado por uma palavra só, entre várias do cliente, agora sai com
--    certeza = false. O aviso mostra, mas não segura o enviar, e não grava
--    em "Produto em falta" (passo 5).
--  * O aviso não deixava registro: chat_avisos_falta (fim do arquivo)
--    guarda cada "não temos" enviado com o que o aviso mostrou e o que o
--    vendedor fez (segurou, usou, fechou).
--
-- Revisão de 23/12 (os 19 "não temos" de 22-23/12 em chat_avisos_falta):
--  * "ibuprofeno 600" punha Ibupril e Alivium como "o próprio produto"
--    (casavam pelo princípio ativo), sem botão Usar, e a lista de outra
--    marca ficava vazia. Agora, se a palavra está no NOME de algum produto,
--    só esses são o produto pedido; as marcas com o mesmo princípio viram
--    "mesmo remédio, outra marca". Princípio ativo só quando nenhum nome casa.
--  * "confort master" virava FR MASTER CARE: o catálogo abrevia (FR CONFORT
--    MAST). Palavra do catálogo que é o começo da palavra do texto (MAST de
--    MASTER, 4+ letras) agora conta como acerto.
--  * "Têm muitas entregas?" achava TAXA DE ENTREGA: taxas saem da busca e
--    ENTREGAS e afins entram nas palavras comuns.
--  * "?", "Valor", "ok" do cliente ocupavam as 4 mensagens lidas: agora só
--    contam mensagens com alguma palavra de 4+ letras, até 6, em 6 h.
--  * Cada produto do aviso diz se é genérico, similar ou de marca (pelo
--    grupo do Trier) e o laboratório: dois "IBUPROFENO 600MG 10CAP MOLE"
--    só se distinguem por ele (Teuto, Medquímica).
--
-- Medição de 30/11 a 20/12 (supabase/diagnostico_nao_temos.sql): em 57
-- de 127 "não temos" o cliente não recebeu nenhuma opção, e essas
-- conversas fecharam 19% contra 43% das que receberam alternativa.
--
-- O app chama esta função quando o texto que o vendedor está digitando
-- parece dizer que falta um produto, e mostra acima do campo:
--   com_nome ........ o próprio produto (pelo nome) COM estoque no sistema:
--                     "confira no balcão antes de dizer que não tem"
--   equivalentes .... outra marca, mesma chave_equivalencia (mesmo
--                     princípio ativo, dose, forma e quantidade) com estoque
--   mesmo_principio . mesmo princípio ativo, outra apresentação. Se só muda
--                     a quantidade na caixa (so_embalagem), pode oferecer;
--                     dose ou forma diferente é só com a farmacêutica
--   parecidos ....... não medicamento (fralda, lenço, cosmético...): mesmo
--                     tipo de produto, outra marca, com estoque e saída
-- Remédio controlado/antimicrobiano (tipo_lista) e troca_restrita vão
-- marcados. Desde 25/12/2026 o app oferece "Usar" também para controlado
-- e para outra dose ou forma (o balconista confere a receita); só
-- troca_restrita continua sem "Usar".
--
-- Como acha o produto (sem extensão: pg_trgm não está instalada):
--  1. Lê primeiro o texto do vendedor; se não achar produto nele, as
--     últimas 4 mensagens do cliente nas últimas 6 h (texto ou áudio
--     transcrito). Foto não dá: sem nome, sem busca.
--  2. Palavras de 4+ letras fora da lista de palavras comuns. Palavra
--     inteira no nome ou no princípio ativo; se não houver nenhuma, aceita
--     o começo da palavra sem a última letra (CLONAZEPAN -> CLONAZEPAM).
--  2b. Ainda sem nada (6+ letras): palavra do nome com as 3 primeiras letras
--     iguais e uma letra de diferença (BUMMIES -> BUMMIS, HUGGUES -> HUGGIES).
--  3. Fica com os produtos que casam mais palavras; empate de uma palavra
--     só, a mais específica (a que casa menos produtos).
--     Uma palavra só que casa mais de 60 produtos (OLEO, PAMPERS) só vale
--     com dose ou tamanho junto ("Pampers XG"); sozinha, "não achei".
--  4. Dose (750MG, 1G), número solto, tamanho (G, XG, P/M) e laboratório
--     (MEDLEY, EMS...) só servem para estreitar, e valem dos dois textos.
--  5. Certeza: o produto casa pelo menos metade das palavras do texto que
--     acharam alguma coisa no catálogo, e, se casa uma palavra só, não há
--     empate com produto achado por outra palavra. "tala para dedo
--     martelo": TALA, DEDO e MARTELO acham produtos diferentes -> sem certeza.
-- O estoque é o do coletor (sync_control 'produto'), não o da hora.
--
-- Quando o vendedor envia o "não temos", chat_registrar_falta_ia (no fim
-- deste arquivo) grava o produto em "Produto em falta" com origem 'ia'.
-- ============================================================

create or replace function chat_alternativas_falta(p_conversa bigint, p_texto text)
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
with
fontes as (
  select 1 as ordem, 'rascunho'::text as fonte, left(coalesce(p_texto, ''), 600) as txt
  union all
  -- o que o cliente escreveu desde a última mensagem da loja (até 6); se a
  -- loja já respondeu algo ("boa tarde"), as 3 últimas dele em 6 h. Só
  -- contam mensagens com alguma palavra de 4+ letras: "?", "Valor?" e "ok"
  -- não tomam o lugar da que diz o produto.
  select 2, 'cliente', coalesce((
    select string_agg(x.t, ' ') from (
      select y.t, y.criado_em, row_number() over (order by y.criado_em desc) as rn
      from (
        select coalesce(case when m.tipo = 'audio' then tr.texto end, m.texto) as t, m.criado_em
        from chat_mensagens m
        left join chat_transcricoes tr on tr.mensagem_id = m.id and tr.status = 'feita'
        where m.conversa_id = p_conversa and m.direcao = 'recebida' and m.apagada_em is null
          and m.criado_em > now() - interval '6 hours'
      ) y
      where y.t ~ '[A-Za-zÀ-ÿ]{4,}' and lower(y.t) !~ '^\s*(valor|quanto|obrigad[oa]|bom dia|boa tarde|boa noite)\W*$'
    ) x
    where x.rn <= 6 and (x.rn <= 3 or x.criado_em > (
      select max(l.criado_em) from chat_mensagens l
      where l.conversa_id = p_conversa and l.direcao = 'enviada' and not l.automatica))), '')
),
norm as (
  select ordem, fonte,
    ' ' || regexp_replace(
      regexp_replace(
        translate(upper(regexp_replace(txt, 'https?://\S+', ' ', 'g')), 'ÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ', 'AAAAAEEEEIIIIOOOOOUUUUC'),
        '[^A-Z0-9,/]+', ' ', 'g'),
      '(\d) (MG|MCG|ML|UI|G)( |$)', '\1\2 ', 'g') || ' ' as t
  from fontes
),
palavras as (
  select n.ordem, n.fonte, w
  from norm n, regexp_split_to_table(btrim(n.t), ' ') w
  where w <> ''
),
comuns(w) as (
  select unnest(string_to_array(
    'TEMOS TENHO FALTA FALTANDO ESGOTOU ESGOTADO ESGOTADA ESGOTARAM ACABOU ESTOQUE MOMENTO '
    || 'INFELIZMENTE DISTRIBUIDORA CHEGOU CHEGAR AINDA PERDAO DESCULPE OBRIGADA OBRIGADO TARDE NOITE '
    || 'TUDO VOCE VOCES QUANTO QUANTOS QUANTA VALOR VALORES PRECO CUSTA CUSTANDO ESTA ESTAO ESSE ESSA '
    || 'ESSES ESSAS ESTE ESTES AQUI PARA PELO PELA COMO MAIS MENOS MUITO ALGUM ALGUMA OUTRO OUTRA '
    || 'OUTROS OUTRAS QUERO QUERIA GOSTARIA PRECISO PRECISANDO TERIA TERIAM TINHA TIVER VENDE VENDEM '
    || 'REMEDIO REMEDIOS MEDICAMENTO MEDICAMENTOS MEDICACAO PRODUTO PRODUTOS MARCA MARCAS GENERICO '
    || 'GENERICOS ORIGINAL REFERENCIA SIMILAR CAIXA CAIXAS COMPRIMIDO COMPRIMIDOS CAPSULA CAPSULAS '
    || 'GOTAS XAROPE POMADA CREME FRALDA FRALDAS TAMANHO SABOR UNIDADE UNIDADES PACOTE PACOTES '
    || 'ENTREGA ENTREGAR MANDAR MANDA MANDE PODE POSSO FAVOR GENTILEZA SENHORA SENHOR AMIGA AMIGO '
    || 'QUAL QUAIS ONDE QUANDO PORQUE ENTAO AGORA HOJE AMANHA SEMANA LOJA FARMACIA RECEITA MEDICO '
    || 'MEDICA DOUTORA DOUTOR TAMBEM SOMENTE APENAS MESMO MESMA NENHUM NENHUMA TODOS TODAS SEMPRE '
    || 'DELE DELA DESSE DESSA DISSO NESSE NESSA ISSO AQUELE AQUELA SERIA FICA ESTAMOS ESTOU SOBRE '
    || 'CARTAO DINHEIRO ENDERECO NUMERO CASA APTO BAIRRO IMAGEM FOTO AUDIO OFERTA PROMOCAO ENCARTE '
    || 'DESCONTO TAXA TROCO VEZES DISPONIVEL ASSADURA ANTICONCEPCIONAL ANTIALERGICO ANTIBIOTICO '
    || 'VITAMINA PRIMEIRA PRIMEIRO SEGUNDA ULTIMO ULTIMA NOSSA NOSSO NOSSOS TRABALHAMOS VAMOS '
    || 'ENCOMENDA PEDIDO PEDIR CONSEGUE CONSIGO OBRIGADAO BOMDIA BOATARDE BOANOITE ADULTO INFANTIL '
    || 'CRIANCA BEBE LIQUIDO PEQUENO GRANDE MEDIO GOTA SPRAY SOLUCAO SUSPENSAO SACHE SACHES '
    || 'ENVELOPE ENVELOPES EFERVESCENTE INJETAVEL AMPOLA SHAMPOO SABONETE CONDICIONADOR '
    || 'DESODORANTE LENCO LENCOS LENCINHO PANTS CALCINHA PAGO PAGAR PRESSA TRANSFERENCIA '
    || 'COMPROVANTE CHAVE PAGAMENTO ENTREGAS ENTREGADOR ENTREGADORES MOTOQUEIRO MOTOBOY UBER '
    || 'RAPIDO RAPIDA DEMORA DEMORAR DEMORANDO TESTE', ' '))
),
-- taxas (TAXA DE ENTREGA) são itens do caixa, não produto que falta
catalogo as not materialized (
  select * from produto_catalogo where nome not like 'TAXA %'
),
laboratorios(w) as (
  select unnest(string_to_array(
    'MEDLEY EMS GERMED NEOQUIMICA NEO EUROFARMA CIMED PRATI TEUTO SANDOZ GLOBO LEGRAND ACHE '
    || 'BIOLAB CRISTALIA SANOFI MERCK EUROGENERICOS GEOLAB NOVA QUIMICA BRAINFARMA HYPERA '
    || 'ABBOTT TORRENT ZYDUS ACCORD RANBAXY BLAU UNIAO QUIMICA', ' '))
),
termos as (
  select distinct p.ordem, p.fonte, p.w as termo
  from palavras p
  where length(p.w) >= 4 and p.w !~ '\d'
    and p.w not in (select w from comuns) and p.w not in (select w from laboratorios)
),
-- forma do produto como o cliente fala -> como o catálogo abrevia
formas(w, abrev) as (values
  ('POMADA', 'POM'), ('CREME', 'CR'), ('XAROPE', 'XPE'), ('GOTAS', 'GTS'), ('GOTA', 'GTS'),
  ('COMPRIMIDO', 'CP'), ('COMPRIMIDOS', 'CP'), ('CAPSULA', 'CAP'), ('CAPSULAS', 'CAP'),
  ('SPRAY', 'SPR'), ('SOLUCAO', 'SOL'), ('GEL', 'GEL'), ('SUSPENSAO', 'SUSP'),
  ('SACHE', 'SAC'), ('SACHES', 'SAC'), ('ENVELOPE', 'ENV'), ('ENVELOPES', 'ENV'),
  ('EFERVESCENTE', 'EFERV'), ('INJETAVEL', 'AMP'), ('AMPOLA', 'AMP'),
  ('SHAMPOO', 'SH'), ('SABONETE', 'SAB'), ('CONDICIONADOR', 'COND'), ('DESODORANTE', 'DES'),
  -- FRALDA não entra: o cliente chama a roupa íntima (ROUP INT) de fralda
  ('LENCO', 'LENC'), ('LENCOS', 'LENC'), ('LENCINHO', 'LENC'),
  ('ADULTO', 'AD'), ('PANTS', 'PANTS'), ('CALCINHA', 'PANTS')
),
-- tamanho como o cliente fala -> também como o catálogo escreve (G/XG = G/EG)
extras as (
  select distinct p.ordem, s.extra
  from palavras p
  left join formas f on f.w = p.w,
  unnest(case coalesce(f.abrev, p.w)
      when 'XG' then array['XG','EG'] when 'EG' then array['EG','XG']
      when 'G/XG' then array['G/XG','G/EG'] when 'G/EG' then array['G/EG','G/XG']
      when 'PM' then array['PM','P/M'] when 'P/M' then array['P/M','PM']
      else array[coalesce(f.abrev, p.w)] end) s(extra)
  where p.w ~ '^\d+(,\d+)?(MG|MCG|ML|UI|G)?$'
     or p.w in ('RN','P','M','G','XG','XXG','XXXG','EG','PM','P/M','G/XG','G/EG','M/G','SR','XR','LP','D')
     or p.w in (select w from laboratorios)
     or f.w is not null
),
nome_inteiro as (
  select t.ordem, t.fonte, t.termo, c.codigo
  from termos t
  join catalogo c on (' ' || c.nome || ' ') like ('% ' || t.termo || ' %')
),
-- o catálogo abrevia: MAST (de MASTER) em FR CONFORT MAST. Palavra do nome
-- com 4+ letras que é o começo da palavra do texto conta como acerto, mas
-- só para produto que já casou outra palavra inteira ("confort master"):
-- sozinha, PARA de "paracetamol" acharia qualquer coisa
abreviado as (
  select distinct t.ordem, t.fonte, t.termo, c.codigo
  from termos t
  join catalogo c on (' ' || c.nome) like ('% ' || left(t.termo, 4) || '%')
  cross join lateral regexp_split_to_table(c.nome, '[^A-Z0-9]+') w
  where length(t.termo) >= 5 and length(w) >= 4 and length(w) < length(t.termo)
    and t.termo like w || '%'
    and exists (select 1 from nome_inteiro n
                where n.ordem = t.ordem and n.codigo = c.codigo and n.termo <> t.termo)
),
-- princípio ativo só quando a palavra não está no nome de nenhum produto:
-- "ibuprofeno 600" é o IBUPROFENO 600MG; Ibupril e Alivium (mesmo
-- princípio) vão para "mesmo remédio, outra marca", com o botão Usar
exato as (
  select * from nome_inteiro
  union
  select * from abreviado
  union
  select t.ordem, t.fonte, t.termo, c.codigo
  from termos t
  join catalogo c on (' ' || coalesce(c.principio_ativo, '') || ' ') like ('% ' || t.termo || ' %')
  where not exists (select 1 from nome_inteiro n where n.ordem = t.ordem and n.termo = t.termo)
),
prefixo as (
  select t.ordem, t.fonte, t.termo, c.codigo
  from termos t
  join catalogo c
    on (' ' || c.nome) like ('% ' || left(t.termo, length(t.termo) - 1) || '%')
    or (' ' || coalesce(c.principio_ativo, '')) like ('% ' || left(t.termo, length(t.termo) - 1) || '%')
  where length(t.termo) >= 6
    and not exists (select 1 from exato e where e.ordem = t.ordem and e.termo = t.termo)
),
-- uma letra de diferença (a mais, a menos ou trocada): tirar a letra i dos
-- dois (mesmo tamanho) ou só do maior tem que dar a mesma palavra
uma_letra as (
  select distinct t.ordem, t.fonte, t.termo, c.codigo
  from termos t
  join catalogo c on (' ' || c.nome) like ('% ' || left(t.termo, 3) || '%')
  cross join lateral regexp_split_to_table(c.nome, '[^A-Z0-9]+') w
  where length(t.termo) >= 6
    and not exists (select 1 from exato e where e.ordem = t.ordem and e.termo = t.termo)
    and not exists (select 1 from prefixo p where p.ordem = t.ordem and p.termo = t.termo)
    and left(w, 3) = left(t.termo, 3)
    and w <> t.termo
    and abs(length(w) - length(t.termo)) <= 1
    and exists (
      select 1 from generate_series(1, greatest(length(w), length(t.termo))) i
      where case
        when length(w) = length(t.termo)
          then overlay(w placing '' from i for 1) = overlay(t.termo placing '' from i for 1)
        when length(w) > length(t.termo) then overlay(w placing '' from i for 1) = t.termo
        else overlay(t.termo placing '' from i for 1) = w
      end)
),
casa as (select * from exato union select * from prefixo union select * from uma_letra),
-- primeira fonte que achou alguma coisa (texto do vendedor antes do cliente)
fonte as (select min(ordem) as ordem from casa),
casa1 as (select c.* from casa c join fonte f using (ordem)),
por_termo as (select termo, count(*) as n from casa1 group by termo),
pontos as (
  select c.codigo, count(*) as acertos, min(pt.n) as especificidade, min(c.termo) as termo
  from casa1 c join por_termo pt using (termo)
  group by c.codigo
),
melhores as (
  select p.* from pontos p
  where p.acertos = (select max(acertos) from pontos)
    and (p.acertos > 1 or
      p.especificidade = (select min(especificidade) from pontos where acertos = 1))
),
-- dose/tamanho valem dos dois textos: o vendedor escreve "Mastersoft em
-- falta" e o cliente tinha dito "G/XG"
com_extra as (
  select m.codigo, m.termo, m.acertos, m.especificidade,
    (select count(*) from extras e
      where (' ' || c.nome || ' ') ~ (' ' || e.extra || '(MG|MCG|ML|G|CP|UN|U)? ')) as n_extra
  from melhores m join produto_catalogo c using (codigo)
),
-- uma palavra só que casa com muita coisa ("óleo de gerânio" -> OLEO, 290
-- produtos) não identifica o produto, a não ser que dose ou tamanho estreite
-- ("Pampers XG", "dipirona 1g"): sem isso, melhor dizer que não achou
pedido as (
  select ce.codigo, ce.termo from com_extra ce
  where ce.n_extra = (select max(n_extra) from com_extra)
    and (ce.n_extra > 0 or ce.acertos > 1 or ce.especificidade <= 60)
),
alvo as (
  select c.*, nullif(btrim(coalesce(c.tipo_lista, '')), '') is not null as controlado
  from produto_catalogo c join pedido p using (codigo)
),
-- passo 5: o produto casa ao menos metade das palavras que acharam algo, e
-- produto de uma palavra só não empata com produto de outra palavra
certeza as (
  select exists (select 1 from alvo)
    and coalesce((select max(acertos) from pontos), 0) * 2 >= (select count(*) from por_termo)
    and not ((select max(acertos) from pontos) = 1
             and (select count(distinct termo) from pedido) > 1) as ok
),
-- venda dos últimos 30 dias: ordena os parecidos pelo que sai
saida as (
  select vi.codigo_produto as codigo, sum(vi.quantidade_produtos) as qtd
  from venda_itens vi join vendas v on v.id = vi.venda_id
  where v.tipo_cancelamento is null and v.data_emissao >= current_date - 30
  group by vi.codigo_produto
),
restrito(re) as (
  select 'LEVOTIROXINA|VARFARINA|FENITOINA|CARBAMAZEPINA|CARBONATO DE LITIO|DIGOXINA|'
      || 'CICLOSPORINA|TACROLIMO|VALPRO|DIVALPROEX|LAMOTRIGINA|TEOFILINA|FENOBARBITAL'
),
-- tipo pelo GRUPO do Trier (a categoria vem trocada: genérico com categoria
-- ETICO); laboratório pela marca. Os dois aparecem no aviso e o tipo entra
-- na frase do "Usar" ("Mas temos o genérico...")
com_nome as (
  select a.codigo, a.nome, a.estoque_atual as estoque, a.preco_venda as preco, a.controlado,
    case when a.grupo like 'GENERICO%' then 'generico' when a.grupo like 'SIMILAR%' then 'similar'
         when a.grupo like 'ETICO%' then 'marca' end as tipo,
    nullif(btrim(a.marca), '') as laboratorio
  from alvo a where a.estoque_atual > 0
  order by a.estoque_atual desc limit 5
),
-- o produto que vai para "Produto em falta" se o vendedor enviar o "não
-- temos" (chat_registrar_falta_ia): o zerado que mais saiu; só se todos
-- têm saldo no sistema vira ruptura de gôndola (não entra na compra), o
-- de mais saldo. Na dúvida, falta real: deixar de comprar custa mais.
falta as (
  select a.codigo, a.nome, a.estoque_atual > 0 as tem_saldo
  from alvo a left join saida s on s.codigo = a.codigo
  order by (a.estoque_atual > 0), coalesce(s.qtd, 0) desc, a.estoque_atual desc, a.nome
  limit 1
),
equivalentes as (
  select c.codigo, c.nome, c.estoque_atual as estoque, c.preco_venda as preco,
    nullif(btrim(coalesce(c.tipo_lista, '')), '') is not null as controlado,
    coalesce(c.principio_ativo, '') ~ (select re from restrito) as restrita,
    case when c.grupo like 'GENERICO%' then 'generico' when c.grupo like 'SIMILAR%' then 'similar'
         when c.grupo like 'ETICO%' then 'marca' end as tipo,
    nullif(btrim(c.marca), '') as laboratorio
  from produto_catalogo c
  where c.estoque_atual > 0
    and c.chave_equivalencia in (select chave_equivalencia from alvo where chave_equivalencia is not null)
    and c.codigo not in (select codigo from alvo)
  order by c.estoque_atual desc, c.preco_venda
  limit 5
),
-- so_embalagem: mesma chave tirando a quantidade (Torsilax 12CP x 30CP):
-- é o mesmo remédio em outra caixa, pode oferecer; o resto (outra dose,
-- outra forma) é com a farmacêutica
mesmo_principio as (
  select c.codigo, c.nome, c.estoque_atual as estoque, c.preco_venda as preco,
    nullif(btrim(coalesce(c.tipo_lista, '')), '') is not null as controlado,
    coalesce(c.principio_ativo, '') ~ (select re from restrito) as restrita,
    regexp_replace(coalesce(c.chave_equivalencia, ''), '\|[^|]*$', '') in (
      select regexp_replace(a.chave_equivalencia, '\|[^|]*$', '') from alvo a
      where a.chave_equivalencia is not null) as so_embalagem,
    case when c.grupo like 'GENERICO%' then 'generico' when c.grupo like 'SIMILAR%' then 'similar'
         when c.grupo like 'ETICO%' then 'marca' end as tipo,
    nullif(btrim(c.marca), '') as laboratorio
  from produto_catalogo c
  where c.estoque_atual > 0
    and c.principio_ativo in (select principio_ativo from alvo where principio_ativo is not null)
    and c.codigo not in (select codigo from alvo)
    and c.codigo not in (select codigo from equivalentes)
    and (c.chave_equivalencia is null
         or c.chave_equivalencia not in (select chave_equivalencia from alvo where chave_equivalencia is not null))
  order by 7 desc, c.estoque_atual desc
  limit 5
),
-- não medicamento: mesmo tipo (1ª palavra do nome: FR, ROUP, LENC, SH...),
-- mesmo grupo, outra marca, mesmo tamanho se o texto disse, adulto se for
tamanhos as (
  select distinct e.extra as tam
  from extras e
  where e.extra in ('RN','P','M','G','XG','XXG','XXXG','EG','PM','P/M','G/XG','G/EG','M/G')
),
tipo_alvo as (
  -- adulto: alguma fralda pedida é de adulto (FR ... AD)
  select distinct split_part(a.nome, ' ', 1) as tipo, btrim(a.grupo) as grupo,
    bool_or(' ' || a.nome || ' ' like '% AD %') over (partition by split_part(a.nome, ' ', 1)) as adulto
  from alvo a
  where a.principio_ativo is null
    and btrim(a.grupo) in ('PERFUMARIA', 'FRALDAS', 'LINHA GERAL', 'LEITES', 'CHOCOLATE', 'SORVETE')
    and not exists (select 1 from alvo x where x.principio_ativo is not null)
),
parecidos as (
  select c.codigo, c.nome, c.estoque_atual as estoque, c.preco_venda as preco, false as controlado
  from produto_catalogo c
  join tipo_alvo t on split_part(c.nome, ' ', 1) = t.tipo and btrim(c.grupo) = t.grupo
  left join saida s on s.codigo = c.codigo
  where c.estoque_atual > 0
    and c.codigo not in (select codigo from alvo)
    and (' ' || c.nome || ' ') not like ('% ' || (select min(termo) from pedido) || ' %')
    -- fralda de adulto (FR ... AD) não vira infantil, nem infantil vira de
    -- adulto; roupa íntima já é adulto
    and (t.tipo <> 'FR' or t.adulto = (' ' || c.nome || ' ' like '% AD %'))
    and (not exists (select 1 from tamanhos)
         or exists (select 1 from tamanhos z where (' ' || c.nome || ' ') like ('% ' || z.tam || ' %')))
  order by coalesce(s.qtd, 0) desc, c.estoque_atual desc
  limit 5
)
select case when not chat_pode_ver() then null else jsonb_build_object(
  'fonte', (select fonte from casa1 limit 1),
  'termo', (select min(termo) from pedido),
  'estoque_em', (select last_synced_at from sync_control where entity_name = 'produto'),
  'achou', exists (select 1 from alvo),
  'certeza', (select ok from certeza),
  'falta', (select to_jsonb(f) from falta f),
  'com_nome', coalesce((select jsonb_agg(to_jsonb(x)) from com_nome x), '[]'::jsonb),
  'equivalentes', coalesce((select jsonb_agg(to_jsonb(x)) from equivalentes x), '[]'::jsonb),
  'mesmo_principio', coalesce((select jsonb_agg(to_jsonb(x)) from mesmo_principio x), '[]'::jsonb),
  'parecidos', coalesce((select jsonb_agg(to_jsonb(x)) from parecidos x), '[]'::jsonb)
) end
$$;

revoke execute on function chat_alternativas_falta(bigint, text) from public, anon, authenticated;
grant execute on function chat_alternativas_falta(bigint, text) to authenticated;

-- ============================================================
-- "Não temos" enviado no chat -> "Produto em falta", marcado como
-- detectado pela IA. O app chama ao enviar a mensagem; aqui o banco acha
-- o produto (a mesma busca do aviso) e grava, uma vez por produto por dia
-- (se alguém já registrou o produto hoje, à mão ou pela IA, não repete).
-- Produto não identificado pelo nome (foto, nome fora do catálogo) não é
-- gravado: sem produto, a lista de compras não teria o que fazer com ele.
-- ============================================================
alter table produtos_em_falta
  add column if not exists origem text not null default 'manual';
alter table produtos_em_falta drop constraint if exists produtos_em_falta_origem_check;
alter table produtos_em_falta
  add constraint produtos_em_falta_origem_check check (origem in ('manual', 'ia'));
alter table produtos_em_falta
  add column if not exists conversa_id bigint references chat_conversas(id) on delete set null;
-- o que o vendedor escreveu: para o gestor conferir se a IA acertou
alter table produtos_em_falta
  add column if not exists trecho_chat text;

-- coluna nova sempre no fim (create or replace view não aceita no meio)
create or replace view vw_produtos_em_falta as
select
  pef.id,
  pef.nome_produto,
  pef.codigo_produto,
  pef.data,
  case
    when exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor')
    then coalesce(vd.nome, 'Gestor(a) da Farmácia')
    else null
  end as nome_registrado_por,
  pef.tem_saldo_estoque,
  pef.origem = 'ia' as detectado_ia,
  pef.trecho_chat
from produtos_em_falta pef
left join profiles perfil_registro on perfil_registro.id = pef.registrado_por
left join vendedores vd on vd.codigo = perfil_registro.codigo_vendedor;

create or replace function chat_registrar_falta_ia(p_conversa bigint, p_texto text)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_busca jsonb;
  v_falta jsonb;
  v_codigo integer;
  v_hoje date := (now() at time zone 'America/Fortaleza')::date;
  v_id bigint;
begin
  if not chat_pode_ver() then return null; end if;
  v_busca := chat_alternativas_falta(p_conversa, p_texto);
  -- sem certeza do produto (passo 5), melhor não gravar do que gravar errado
  if coalesce((v_busca ->> 'certeza')::boolean, false) is not true then return null; end if;
  v_falta := v_busca -> 'falta';
  if v_falta is null or jsonb_typeof(v_falta) <> 'object' then return null; end if;
  v_codigo := (v_falta ->> 'codigo')::integer;
  -- dois vendedores mandando "não temos" do mesmo produto ao mesmo tempo
  perform pg_advisory_xact_lock(hashtext('produtos_em_falta_ia'), v_codigo);
  if exists (select 1 from produtos_em_falta where codigo_produto = v_codigo and data = v_hoje) then
    return null;
  end if;
  insert into produtos_em_falta
    (nome_produto, codigo_produto, data, registrado_por, tem_saldo_estoque, origem, conversa_id, trecho_chat)
  values
    (v_falta ->> 'nome', v_codigo, v_hoje, auth.uid(), (v_falta ->> 'tem_saldo')::boolean, 'ia',
     p_conversa, left(p_texto, 300))
  returning id into v_id;
  return v_id;
end $$;

revoke execute on function chat_registrar_falta_ia(bigint, text) from public, anon, authenticated;
grant execute on function chat_registrar_falta_ia(bigint, text) to authenticated;

-- ============================================================
-- Registro do aviso: uma linha por "não temos" enviado pelo app, com o que
-- o aviso mostrou (aviso: termo, certeza e os códigos de cada lista) e o
-- que o vendedor fez. É o que permite medir se o aviso ajuda, e não só se
-- o vendedor ofereceu alternativa.
--   mostrado ... o aviso estava na tela em algum momento antes de enviar
--   segurou .... o primeiro "enviar" foi segurado
--   usou ....... código do produto do "Usar" (null = não usou)
--   fechou ..... fechou o aviso no X
-- Leitura pelo SQL Editor; o app só grava, pela função abaixo.
-- ============================================================
create table if not exists chat_avisos_falta (
  id bigserial primary key,
  criado_em timestamptz not null default now(),
  conversa_id bigint references chat_conversas(id) on delete set null,
  autor uuid,
  texto text,
  mostrado boolean not null default false,
  segurou boolean not null default false,
  usou integer,
  fechou boolean not null default false,
  aviso jsonb
);
create index if not exists chat_avisos_falta_criado_em on chat_avisos_falta (criado_em);
alter table chat_avisos_falta enable row level security;

create or replace function chat_registrar_aviso_falta(
  p_conversa bigint, p_texto text, p_mostrado boolean, p_segurou boolean,
  p_usou integer, p_fechou boolean, p_aviso jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not chat_pode_ver() then return; end if;
  insert into chat_avisos_falta (conversa_id, autor, texto, mostrado, segurou, usou, fechou, aviso)
  values (p_conversa, auth.uid(), left(p_texto, 300), coalesce(p_mostrado, false),
    coalesce(p_segurou, false), p_usou, coalesce(p_fechou, false),
    case when pg_column_size(p_aviso) <= 8000 then p_aviso end);
end $$;

revoke execute on function chat_registrar_aviso_falta(bigint, text, boolean, boolean, integer, boolean, jsonb)
  from public, anon, authenticated;
grant execute on function chat_registrar_aviso_falta(bigint, text, boolean, boolean, integer, boolean, jsonb)
  to authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select chat_alternativas_falta(0, 'Flux SR não temos');
-- select chat_alternativas_falta(0, 'mastersoft G/XG em falta');
-- (como SQL Editor não é um usuário do app, chat_pode_ver() dá falso e a
--  resposta vem null; para testar ali, troque a última linha por "else" à mão)
