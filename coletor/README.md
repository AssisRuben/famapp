# Coletor SGF → Supabase

Workflow n8n que sincroniza Trier SGF → Supabase, rodando na VPS/EasyPanel
que vocês já operam (decisão registrada na conversa: reaproveitar infra
existente em vez de criar uma nova — Supabase Edge Function/Cloudflare
Worker foram descartados por esse motivo).

## O que tem aqui

- `sgf-incremental.n8n.json` — o workflow (importar no n8n)
- `migracao_coletor.sql` — SQL que precisa rodar no Supabase **antes** da
  primeira execução do workflow
- `testar_workflow.js` — script Node standalone que roda os Code nodes do
  workflow com dados falsos e imprime o SQL gerado, pra revisar depois de
  qualquer edição (`node coletor/testar_workflow.js`)
- `mensagemGrupoFarmácia.json` — workflow n8n separado (não sincroniza
  nada com o Supabase, só lê a tabela `conteúdo` já existente): todo dia
  às 18h busca o tema do dia, gera um texto engajador via IA e manda pro
  grupo de WhatsApp de **clientes**. Ver "Sugestão: treinamento diário do
  balconista" abaixo pra uma ideia de workflow irmão, mesma arquitetura,
  mas mandando dica de treinamento pro grupo **interno da equipe**.

## Passo a passo

### 1. Rodar a migração

No SQL Editor do projeto Supabase real (`ggzuchqfepjbsyadfcnk`), cole e
rode `migracao_coletor.sql`. Ela só adiciona uma constraint que faltava
em `venda_itens` (necessária pro upsert não duplicar item a cada sync) —
não mexe em dado existente.

### 2. Criar as credenciais no n8n

**a) `SGF Trier - Bearer`** (tipo *Header Auth*):
- Header name: `Authorization`
- Header value: `Bearer <token que a Trier liberou>`

O token não vai em nenhum arquivo deste repositório — só nesse cofre de
credenciais do n8n. Se quiser referência de onde ele está documentado
temporariamente, veja `.env.local` na raiz do projeto (git-ignorado).

**b) `Supabase Postgres`** (tipo *Postgres*):
- **Não use a conexão direta** (`db.<project-ref>.supabase.co`) — ela só
  tem endereço IPv6, e boa parte de VPS não tem saída IPv6 configurada
  (foi exatamente o que aconteceu testando este workflow: `ENETUNREACH`
  no IPv6 da conexão direta). Use o **Session Pooler**: Supabase →
  Settings → Database → seção "Connection Pooling" → modo **Session**
  → copie o Host de lá (formato `aws-<N>-<região>.pooler.supabase.com`,
  o `<N>` varia por projeto) e a porta (**5432** no modo Session).
- Database: `postgres`
- User: **`postgres.<project-ref>`** (não é só `postgres` — o pooler
  atende vários projetos no mesmo host/porta e usa o user pra saber qual
  banco rotear; sem o sufixo dá erro `no tenant identifier provided`)
- **Não use o Transaction Pooler** (porta 6543): o workflow manda várias
  instruções SQL separadas por `;` numa chamada só (o `INSERT` e o
  `UPDATE` do cursor juntos), e o modo transaction do PgBouncer/Supavisor
  não lida bem com isso — é pensado pra muitas conexões curtas
  (serverless), não pra esse padrão.
- Cuidado com espaço em branco colado sem querer no campo Database
  (`"postgres "` com espaço no fim já causou `database "postgres " does
  not exist` ao testar isso).

### 3. Importar o workflow

n8n → Workflows → Import from File → `sgf-incremental.n8n.json`.

Cada entidade tem 3 nós em sequência: **Postgres** (lê o cursor) →
**HTTP Request** (chama a API SGF, autenticado via credencial Header
Auth) → **Code** (monta o SQL de upsert a partir da resposta) →
**Postgres** (executa). Depois de importar, abra os nós de Postgres e
de HTTP Request e confirme que reconheceram as credenciais pelo nome —
se não, selecione manualmente as que você criou no passo 2.

> Versão anterior deste workflow tentava chamar a API de dentro do
> próprio `Code` node via `this.helpers.httpRequestWithAuthentication` —
> **não funciona em toda instalação de n8n** (erro: "function ... is not
> supported in the Code Node"). Por isso a chamada HTTP virou um nó
> nativo separado; o `Code` node só processa a resposta.

### 4. Primeira execução (carga histórica)

Como o cursor em `sync_control` começa em `2000-01-01`, a primeira
execução do workflow (`Execute Workflow` manual, ou deixe o Schedule
Trigger disparar) já traz **todo o histórico** via `obter-alterados`
com essa janela larga — funciona como uma carga inicial, sem precisar de
um workflow separado de `obter-todos`.

**Atenção — risco real, não só teórico**: não implementei paginação de
verdade. Cada chamada pede até 999 registros — limite da própria API
(valores maiores retornam 400 "não pode ser superior a 999") — e
`primeiroRegistro` fica **fixo em `0`**, nunca incrementa. Isso significa
que se uma janela tiver mais de 999 registros alterados, o workflow
sempre pede a mesma "página 0", e mesmo assim o cursor avança pra
`dataFinal` (= "agora") no fim do ciclo. Diferente do que uma versão
anterior desta nota dizia, os registros que ficaram de fora da página
**podem ser perdidos de vez**: uma vez que o cursor passa da janela de
tempo onde aquele registro "vivia" (pela API filtrar por data de
alteração), ele não aparece mais em nenhuma busca futura. Como a
farmácia tem histórico desde 2016, é bem provável que a carga inicial
via este workflow incremental não tenha coberto tudo antes do cursor
"fechar a porta" pra trás — ver plano de backfill abaixo.

### 5. Ativar

Depois de testar manualmente uma vez e conferir os dados no Supabase,
ative o workflow (Schedule Trigger a cada 15 min).

## Escopo desta primeira versão

Sincroniza: **vendedor, cliente, venda + itens, atendimentos diários por
vendedor**. Deliberadamente **fora** desta versão: `fornecedores`,
`compras` (usados por Campanhas/Compras, hoje ainda mockados no app) —
mesmo escopo original documentado no `README.md` da raiz. Posso
estender pra essas entidades depois, o padrão é o mesmo (ler cursor →
buscar alterados → upsert).

**[17/08/2026] `produto_catalogo` deixou de ficar de fora** — ganhou
workflow próprio (`sgf-produto-diario.n8n.json`, 1x/dia às 07:00, não
15 em 15 min: catálogo inteiro via `obter-todos-v1`, não dá pra pedir
"alterado recentemente" pra estoque que muda toda hora, e paginar o
catálogo inteiro a cada 15 min seria pesado à toa). Motivo: o relatório
de WhatsApp "estoque zerado" (`whatsapp_estoque_giro_alto_zerado.n8n.json`)
não dava baixa em produto que recebia entrada, porque `estoque_atual`
só era atualizado manualmente via `backfill_periodo.js`. Compras e
Precificação também dependiam desse mesmo dado parado — corrige os
três de uma vez.

## Formato de data exigido pela Trier

A API rejeita ISO com `Z`/milissegundos (`2000-01-01T03:00:00.000Z`) com erro
`Erro na conversao da data de inicio`. Ela espera
`YYYY-MM-DDTHH:mm:ss-0300` (offset sem dois-pontos, sem `Z`, sem ms). Por
isso os nós "Ler cursor - X" não devolvem mais só `last_cursor` cru — eles
já formatam `data_inicial`/`data_final` nesse formato via `to_char(...) ||
'-0300'` direto no Postgres (offset fixo porque o Brasil não tem mais
horário de verão desde 2019). Os nós "Buscar ... (API)" consomem
`$json.data_inicial`/`$json.data_final` em vez de `$json.last_cursor`/
`$now.toISO()`.

## FKs entre venda e cliente/vendedor

Os 4 fluxos (vendedor, cliente, atendimentos, venda) rodam em paralelo a
partir do Schedule Trigger — não há garantia de que o cliente/vendedor já
esteja sincronizado quando a venda que o referencia chega (pode nem
aparecer ainda no `obter-alterados` se não mudou recentemente). Pra não
violar a FK (`vendas_codigo_cliente_fkey` / `vendas_codigo_vendedor_fkey`
/ `venda_itens_codigo_vendedor_fkey`), os nós **"Mapear vendas"** e
**"Preparar itens e cursor"** inserem um registro-esqueleto (`INSERT ...
ON CONFLICT (codigo) DO NOTHING`, só com o código e, no caso de
vendedor, um nome placeholder `'(pendente sincronizacao)'` já que
`vendedores.nome` é `NOT NULL`) antes do INSERT principal, pra cada
código de cliente/vendedor referenciado no lote. Quando o sync real
desse cliente/vendedor rodar (mesmo ciclo ou um futuro), o upsert dele
sobrescreve o esqueleto com os dados de verdade.

## Backfill histórico único (`backfill_periodo.js`)

Implementado em 30/07/2026 — **não** como workflow n8n (plano original,
ver histórico abaixo), e sim como script Node standalone, porque o
pedido mudou de "rotina recorrente" pra "importação de um período fixo,
uma única vez" — nesse caso um loop de paginação em JS puro é mais
simples de escrever certo (e de testar) do que montar o mesmo loop com
nós de n8n.

**O que faz, diferente do `sgf-incremental.n8n.json`:**
- **Paginação de verdade**: incrementa `primeiroRegistro` em passos de
  999 até a API devolver menos que isso — testado com mock simulando
  2038 registros em 3 páginas, acumulou certo.
- Cobre **7 entidades**, não só as 4 do incremental: vendedor, cliente,
  venda+itens, atendimentos (mesmo mapeamento de campos do
  `sgf-incremental.n8n.json`, só trocando interpolação de string por
  parâmetros `$1,$2,...`) **e também produto (`produto_catalogo`),
  fornecedor e compra+itens**, que o incremental de 15 min
  deliberadamente não cobre (ver "Escopo desta primeira versão" acima).
- **Não mexe em `sync_control`** — é um script à parte, o incremental
  de 15 min continua com o próprio cursor, sem interferência.
- Produto/fornecedor: sem filtro de data (`obter-todos`) — é sempre "o
  catálogo atual", não faz sentido pedir "produtos alterados entre X e
  Y" pra um cadastro que pode não ter mudado há anos mas continua
  vendendo. Venda/atendimentos/compra: filtrados pelo período
  (`obter-alterados` com `dataInicial`/`dataFinal`).
- **`compras`/`compras_itens` não são idempotentes** — essas duas
  tabelas não tinham nenhuma constraint única (ficaram vazias até
  agora), então o script faz `INSERT` direto. Rodar o script duas vezes
  duplica as compras do período; se precisar rodar de novo, `TRUNCATE
  compras, compras_itens` antes (cai em cascata via FK). As outras 5
  entidades usam `ON CONFLICT` e são seguras de rodar mais de uma vez.

### Como rodar

```bash
cd coletor
npm install
TRIER_TOKEN="<mesmo Bearer da credencial 'SGF Trier - Bearer' no n8n>" \
DATABASE_URL="<connection string do Session Pooler do Supabase, porta 5432>" \
node backfill_periodo.js
```

Por padrão pega `01/01/2026` até agora e roda as 7 entidades. Pra
retomar depois de uma falha parcial sem repetir tudo, use
`ENTIDADES="produto,fornecedor,compra"` (lista separada por vírgula,
mesmos nomes usados no log de saída). Ver comentário no topo do arquivo
pra todas as variáveis de ambiente aceitas.

<details>
<summary>Plano original (n8n, descartado em favor do script acima)</summary>

Ideia inicial, antes de saber que era importação única: workflow n8n
separado do incremental, com loop de paginação via nó Code + IF,
resetando `sync_control.last_cursor` pra `2026-01-01` antes de rodar
(os upserts com `ON CONFLICT` tornariam isso seguro — reprocessar
período já sincronizado não duplicaria nada) e atualizando o cursor pra
"agora" ao terminar cada entidade, pra o incremental de 15 min continuar
dali sem buraco. Rodar de madrugada, pra não competir com o incremental
nem com o uso normal do sistema. Superado pelo script Node porque, sendo
execução única, não precisa da infraestrutura de agendamento/cursor do
n8n — só precisa rodar uma vez e terminar.
</details>

## Desempenho das tabelas com histórico completo

Motivo da pergunta: depois do backfill acima, as tabelas `vendas` e
`venda_itens` vão ter todo o histórico desde 2016, não só o que já foi
sincronizado. Conclusão (30/07/2026, sem mudança de código necessária):

- Os índices que importam já existem em `supabase/schema.sql`:
  `idx_vendas_data_emissao`, `idx_vendas_vendedor`, `idx_vendas_cliente`
  em `vendas`; `idx_itens_venda`, `idx_itens_vendedor`, `idx_itens_produto`
  em `venda_itens`. Pra uma farmácia, mesmo com histórico desde 2016,
  isso fica na casa de alguns milhões de linhas — tamanho "médio" pra
  Postgres, não é volume que preocupa com os índices certos.
- As views analíticas (`vw_metricas_vendedor_diario`,
  `vw_ranking_vendedores_dia` etc.) são views normais (não
  materializadas) com `GROUP BY`/`JOIN` sobre `vendas`+`venda_itens`
  inteiras. Ficam rápidas **desde que quem consulta sempre filtre por
  data** (o Dashboard/Metas do app já fazem isso) — o Postgres empurra
  esse filtro pra dentro do índice de data. Uma consulta sem filtro de
  data (tipo "total desde sempre") varreria tudo — isso é sobre como a
  query é escrita, não algo que precisa mudar no banco agora.
- Recomendação pra depois do backfill (não antes): rodar `ANALYZE` nas
  tabelas afetadas, pra o planejador de consultas atualizar as
  estatísticas com o volume novo em vez de esperar o autovacuum passar
  sozinho.

## Coisas que valem revisão futura

- **[RESOLVIDO 26/08/2026] Devolução é um mecanismo DIFERENTE de
  cancelamento/estorno — endpoint separado**: depois de reativar o
  filtro de cancelamento (item logo abaixo), comparação nota a nota
  contra a API bruta da Trier fechou em 99,95% (só 2 notas de diferença
  em 3.827), mas contra o relatório oficial "Totais por Vendedor"
  ("VENDAS MENOS DEVOLUÇÕES") ainda sobrava um gap de 41 notas/~R$1.900
  no período 01-25/08 — o mesmo "resíduo de ~1,4%" já documentado antes
  (ver pendência mais abaixo). Causa: uma nota devolvida sincroniza
  NORMAL via `/venda/obter-alterados-v1`, sem nenhum sinal de devolução
  — `tipoCancelamento` (endpoint de cancelamento) só tinha valor 'E'
  nesse período, nunca 'D' (Devolução), apesar de `docs/api-sgf-openapi.json`
  documentar os dois valores no mesmo campo. O vínculo devolução→nota
  original mora num endpoint totalmente diferente, de PARCELAS DE
  CARTÃO: `/parcelas-cartao/estorno-v1` (`dataEmissaoInicial`/
  `dataEmissaoFinal`, resposta em `{ estornos: [...] }`, cada item com
  `numeroNotaDevolucao`/`totalNotaDevolucao`/`numeroNotaOrigem`/
  `totalNotaOrigem`). Testado: 28 devoluções no período, todas TOTAIS
  (valor devolvido = valor original), todas as 28 notas-origem
  existentes no banco — bateu quase exato com o resíduo (R$1.396,69 de
  R$1.900). Corrigido: `coletor/backfill_devolucoes.js` (novo, marca
  `vendas.tipo_cancelamento = 'D'` na nota-origem — reaproveita o mesmo
  valor que a Trier documenta pro campo, então todo filtro que já
  existe `tipo_cancelamento is null` passa a excluir devolução de
  graça) + fluxo "Devolução" adicionado em `sgf-incremental.n8n.json`
  (sem cursor — o endpoint só filtra por DATA, sem hora, então roda com
  janela fixa de 7 dias pra trás a cada ciclo de 15 min, idempotente).
  Rodado o backfill histórico (01/2026 até hoje): 355 de 365 devoluções
  marcadas (3 sem nota correspondente no banco, mesma explicação de
  sempre). Resultado: gap contra o relatório oficial caiu de 41 pra 13
  notas (R$1.900 → R$510) no período de teste — a Aline bateu EXATO
  (quantidade e valor). **Limitação conhecida**: 7 de 365 devoluções no
  histórico são PARCIAIS (valor devolvido ≠ valor da nota original) —
  ficam de propósito SEM marcar (zerar a nota inteira seria errado),
  nenhum tratamento de devolução parcial existe ainda; é provavelmente
  o que sobra do resíduo de 13 notas.

- **[RESOLVIDO 26/08/2026, supersede os dois itens abaixo] Fluxo de
  Cancelamento reativado — a verificação de 12/08 checou o relatório
  errado**: o suporte da Trier confirmou por WhatsApp, com print do
  relatório "Vendas Excluídas" da própria plataforma, que a nota 750651
  — o exemplo usado em 12/08 pra provar que `tipoCancelamento='E'` era
  falso positivo — **foi excluída de verdade**. A verificação de 12/08
  checou um relatório diferente (que ainda mostrava "Finalizada Caixa"
  pra essa nota) — o status de exclusão não é retroativo nesse outro
  relatório, só aparece em "Vendas Excluídas". Ou seja: o campo
  `tipoCancelamento` do endpoint `/venda/cancelamento/obter-alterados-v1`
  provavelmente estava certo o tempo todo; o erro foi de verificação,
  não do dado da Trier. Confirmado também nessa troca: venda excluída
  **sincroniza normalmente** via `/venda/obter-alterados-v1` (usado no
  dia a dia pelo coletor), sem nenhum campo indicando a exclusão — só
  o endpoint separado de cancelamento tem esse dado, então cruzar os
  dois continua sendo a única forma de saber. Reativado: nó
  "Cancelamento de venda" de volta em `sgf-incremental.n8n.json`
  (reimportar o workflow no n8n) + `backfill_cancelamentos.js` rodado
  de novo pro histórico que sincronizou sem essa marcação desde 12/08 +
  filtro `tipo_cancelamento is null` adicionado também em
  `calcular_metricas_mes()` (Relatório mensal), que não existia em
  12/08. Os outros 6 números de nota do teste original de 12/08 nunca
  foram registrados no repo — não dá pra re-verificar individualmente,
  mas dado que o único exemplo concreto (750651) era genuíno, não há
  mais razão pra desconfiar do campo.

- **[SUPERSEDIDO 26/08/2026 — ver item acima] O fluxo "Cancelamento de venda"
  descrito no item abaixo foi removido** — `tipoCancelamento='E'` do
  endpoint `/venda/cancelamento/obter-alterados-v1` provou ser um sinal
  ruim: ele marca qualquer nota que teve **algum estorno de pagamento**
  no meio do caminho (bem provável: reprocessamento de autorização do
  Farmácia Popular), não só venda genuinamente cancelada. Rodando o
  backfill em produção, **100% do que ele marcou (7 de 7 notas) eram
  vendas normais, finalizadas, sem nada de errado** — ex.: nota 750651,
  R$114,24, "Finalizada Caixa" no relatório da Trier, sem nenhuma nota
  de cancelamento, mesmo assim veio com `tipoCancelamento='E'`. Nenhuma
  das notas genuinamente canceladas (750927/749665/750253) apareceu
  marcada nunca — porque essas nunca sincronizam em primeiro lugar (ver
  achado abaixo), então o `UPDATE` do backfill não tinha o que marcar
  nelas. Ou seja: **o Painel já ficava correto sem esse fluxo** — venda
  cancelada de verdade já não sincroniza via `/venda/obter-alterados-v1`
  (confirmado com múltiplos exemplos reais, inclusive 5 vendas de teste
  canceladas de propósito pelo usuário). Desfeito: nó "Cancelamento de
  venda" removido de `sgf-incremental.n8n.json`; `UPDATE vendas SET
  tipo_cancelamento = NULL WHERE tipo_cancelamento = 'E'` rodado em
  produção pra desmarcar os falsos positivos. `backfill_cancelamentos.js`
  e `migracao_exclui_estorno_desempenho.sql` ficam no repo só como
  histórico — o filtro `tipo_cancelamento is null` nas views continua lá
  (inofensivo, sempre verdadeiro agora que nada mais popula o campo),
  mas não é mais necessário pra nada.

- **[RESOLVIDO 12/08/2026, revertido no mesmo dia, reativado 26/08/2026
  — ver item mais acima] Vendas estornadas contando como venda normal
  no Painel**: achado investigando divergência entre o card Desempenho
  do app e o relatório "Totais por Vendedor" da Trier (mesmo período,
  01/08-12/08, filial 1) — banco com 1.799 vendas/R$109.085,82 contra
  1.778/R$108.147,38 da Trier (que já desconta devolução), sobra de
  ~R$938 espalhada em 5 de 7 vendedores, proporcional ao volume de cada
  um. `tipo_cancelamento` sempre nulo na tabela inteira, mesmo pra notas
  confirmadamente estornadas (checado no relatório "Vendas Excluídas" da
  Trier, ex.: notas 750927/749665/750253 com "TRANSAÇÃO FPOP ESTORNADA").
  Causa raiz confirmada com chamada direta na API:
  `/venda/obter-alterados-v1` (o que o coletor sempre usou pra vendas)
  **nunca** traz `tipoCancelamento`/`numeroNotaOrigem` preenchidos — 0 de
  1.795 registros crus no teste. O dado só existe no endpoint separado
  `/venda/cancelamento/obter-alterados-v1`, que devolveu exatamente 21
  estornos pro mesmo período — o número que faltava pra fechar a conta
  (comparando banco vs. API crua da Trier, sem o relatório subtrair
  devolução, a diferença cai pra 4 notas/R$42, ruído normal de sync, não
  sistêmico). Corrigido: novo fluxo "Cancelamento de venda" em
  `sgf-incremental.n8n.json` (só `UPDATE` em `vendas.tipo_cancelamento`,
  não insere venda nova) + `backfill_cancelamentos.js` pro que já tinha
  sincronizado antes desse fluxo existir + `migracao_exclui_estorno_desempenho.sql`
  filtrando `tipo_cancelamento is null` nas views de Desempenho do
  Painel (decisão do usuário: estorno não deve contar na performance de
  vendedor/vendas — isso substitui a escolha anterior, documentada em
  `migracao_metricas_periodo_customizado.sql`, de propositalmente não
  filtrar). **Reabre a pendência "resíduo de ~1,4%" abaixo** — a
  descartada de "vendas canceladas" foi feita olhando pro mesmo campo
  que agora sabemos que nunca vinha preenchido; vale reaplicar o mesmo
  método (comparar banco vs. `/venda/cancelamento/obter-alterados-v1`
  direto) pro período de julho/26 que gerou aquela investigação.

- **[RESOLVIDO 12/08/2026] Margem bruta do Painel usava critério de
  custo errado + fator de correção chutado (-8%)**: investigação
  disparada pelo usuário perguntando se `vlr_custo_aquisicao` estava
  vindo da API. Confirmado que não — nem esse nem `vlr_custo_produto`
  jamais vêm preenchidos em `venda_itens` (0 de 3.739 itens testados,
  período 01-12/08/2026). A API não tem nenhum campo chamado "custo de
  aquisição" documentado (nem em `VendaItemIntegracaoDto`, nem em
  `ProdutoIntegracaoDto`) — suporte da Trier sugeriu cruzar com
  `/produto/obter-todos-v1`. Testado direto contra a tela da Trier
  (Cadastros > Produtos > Glifage XR código 3434, aba "Inf.
  Adicionais"): o campo lá chamado literalmente **"Custo Aquisição" =
  R$6,95** bate exato com `produto_catalogo.custo_medio` (mapeado de
  `valorCustoMedio` da API, já sincronizado). Corrigido em
  `migracao_custo_aquisicao_desempenho.sql`: `total_custo`/
  `margem_bruta_pct` em `vw_metricas_vendedor_diario/mensal/semanal` e
  `fn_metricas_vendedor_periodo` agora vêm de
  `produto_catalogo.custo_medio × quantidade` (join por
  `codigo_produto`) em vez de `venda_itens.valor_total_custo × 0.92`
  (fator -8% removido — não é mais aproximação, é o campo certo).
  Ressalva aceita: `custo_medio` é o custo de aquisição **atual**
  (última entrada registrada), não o vigente na data de uma venda
  antiga — mesma natureza de aproximação que já existia, só que sobre
  o campo certo agora. Também esclarecido nessa investigação: o campo
  `valorCusto` da API (cotado como candidato alternativo) NÃO é o custo
  de aquisição — bate com "Preço Custo"/Custo Gerencial da tela
  (R$7,20 pro mesmo produto), um valor gerencial à parte.

- **[PENDENTE — precisa de resposta da Trier] Perguntas em aberto pro
  suporte/sistema da Trier** (31/07/2026): consolidação das pendências
  abaixo que não dá pra resolver só com os dados que a API expõe —
  precisa de alguém checando a tela da Trier ou abrindo chamado com o
  suporte:
  1. **Campos nulos em venda recente**: `vlr_custo_produto`,
     `prc_comissao`, `vlr_desconto` (`venda_itens`) e `hora_emissao`
     (`vendas`) vêm vazios da API pra notas recentes. É limitação da
     API pro nosso token/escopo, ou o dado genuinamente não existe
     ainda (ex.: só fecha num batch noturno)? Abrindo uma nota recente
     na tela da Trier, esses campos aparecem preenchidos lá?
  2. **[RESOLVIDO 12/08/2026, sem precisar de resposta da Trier]**
     `valor_total_custo`/`vlr_custo_aquisicao` em `venda_itens` usavam
     critério errado / sempre nulo — resolvido usando
     `produto_catalogo.custo_medio` em vez disso (ver entrada RESOLVIDO
     mais abaixo). Pergunta original pra Trier (API confirmou
     `valorCustoMedio`/`valorCusto` do endpoint de produto sempre
     preenchidos e conferidos contra a tela — não precisou de resposta
     nova deles) fica só como histórico.
  3. **`modelo_venda` sempre `NULL`**: esperado vir vazio, ou é sinal
     de nota ainda não fiscalmente processada?
  4. **Resíduo de ~1,4% no faturamento mensal** (54 notas, R$4.652,76
     em julho/26, depois de descartar cancelamento, duplicata, canal
     ifood/ecommerce, nota de origem e valores negativos): conferir se
     números de nota específicos da nossa base aparecem no relatório
     "Vendas por Vendedor" da Trier do período — se não aparecerem,
     por quê.
  5. **Divergência da Maryana** (R$55,75, dia 31/07/26): existe log ou
     relatório da Trier que mostre o horário exato de cada venda, já
     que `hora_emissao` não vem pela API (item 1 acima)?

- **[RESOLVIDO 31/07/2026] Vendas duplicadas quando `ser_nota_fiscal` é
  nula**: `ON CONFLICT (numero_nota, cod_filial, ser_nota_fiscal)` nunca
  "batia" nesse caso (Postgres trata todo `NULL` como distinto de
  qualquer outro `NULL`), então cada reprocessamento duplicava a venda
  inteira em vez de atualizar — encontrado em produção comparando com
  relatório real da Trier (394 notas no nosso banco vs 148 no relatório
  "Vendas por Vendedor" do mesmo dia; 3.242 vendas duplicadas
  confirmadas). Corrigido em `sgf-incremental.n8n.json` (nós "Mapear
  vendas" e "Preparar itens e cursor") e em `backfill_periodo.js`: nota
  sem série usa `ON CONFLICT (numero_nota, cod_filial)` contra um índice
  parcial novo (`migracao_coletor.sql`, item 4); item sem
  `num_sequencial` passa a usar a posição no array como substituto
  determinístico, em vez de deixar `NULL` (mesma classe de bug, evitada
  na origem em vez de precisar de outro índice). **Rodar
  `migracao_coletor.sql` item 4 no projeto real antes de reativar o
  incremental ou rodar `backfill_periodo.js` de novo** — a limpeza de
  duplicata que já existe tem que rodar antes do índice.
- **[RESOLVIDO 31/07/2026] Duas falhas achadas rodando o fix acima em
  produção**:
  1. A primeira versão do `ON CONFLICT` sem série em
     `backfill_periodo.js` esqueceu o `WHERE ser_nota_fiscal IS NULL`
     na cláusula — pra um índice **parcial**, o Postgres só infere o
     índice se o mesmo `WHERE` aparecer literalmente no `ON CONFLICT`,
     senão dá "no unique or exclusion constraint matching". O
     `sgf-incremental.n8n.json` já tinha isso certo desde o início;
     só o script standalone tinha o bug.
  2. Rodar vendas uma a uma (~31 mil round-trips individuais) derrubou
     a conexão no meio ("Connection terminated unexpectedly") — sessão
     longa demais. `backfill_periodo.js` agora processa vendas em
     lotes de 200 (bem mais rápido, muito menos exposto) e reconecta
     automaticamente (até 3 tentativas) se a conexão cair no meio do
     processo.
- **[RESOLVIDO 31/07/2026] Itens de venda duplicados por instabilidade de
  ordem da API**: a defesa da duplicação de vendas acima (sintetizar
  `num_sequencial` pela posição no array, pra constraint
  `venda_itens_venda_num_sequencial_unique` nunca receber `NULL`) só
  funciona se a Trier devolver os itens de uma nota **sempre na mesma
  ordem** entre chamadas — não devolve. Toda vez que uma venda já
  sincronizada era reprocessada (backfill rodado de novo, ou o n8n
  reprocessando uma nota já sincronizada) e a ordem mudava, o mesmo item
  físico sintetizava um `num_sequencial` diferente do que já estava
  salvo — não batia no `ON CONFLICT`, e a Trier "inseria de novo" um
  item que já existia. Achado investigando divergência do faturamento
  mensal vs relatório real da Trier: **28.643 de 93.944 linhas em
  `venda_itens` eram duplicata (30,5% da tabela), afetando 13.650 de
  32.655 vendas (41,8%), R$774.480,87 inflados** — concentrado nos
  meses anteriores do backfill (o efeito em julho/26 especificamente
  era pequeno, 47 linhas/R$746,77). Corrigido em `backfill_periodo.js`
  e em `sgf-incremental.n8n.json` (nó "Preparar itens e cursor"):
  pararam de tentar casar item por item via chave sintética — agora
  apagam todos os itens da venda antes de reinserir os itens atuais
  (delete-then-reinsert por `venda_id`), imune à ordem da API. Limpeza
  de duplicata já rodada no projeto real (ver `migracao_coletor.sql`
  item 5). **Efeito colateral aceito**: `venda_item_receitas` tem FK
  `on delete cascade` pra `venda_itens.id`, então uma receita anexada
  via app a um item é perdida se aquela venda for ressincronizada —
  sem uso real dessa feature em produção ainda; se passar a ter,
  precisa de lógica extra pra capturar/reanexar a receita antes do
  delete.
- **Custo/comissão/desconto/hora vindo `NULL` pra venda recente**:
  comparando com o relatório real da Trier (31/07/2026), confirmado que
  `vlr_custo_produto`/`prc_comissao`/`vlr_desconto` **e agora também
  `hora_emissao`** vêm `NULL` em `venda_itens`/`vendas`, mesmo com
  `valor_total_bruto`/`valor_total_liquido`/`data_emissao` populados
  certos — 132 de 132 vendas de 31/07 sem hora (100%, não é caso
  isolado). Nomes de campo já conferidos contra
  `docs/api-sgf-openapi.json`, batem (`horaEmissao` documentado como
  ISO 8601 igual `dataEmissao`, e o parser `horaParaPg()` já trata esse
  formato — não é bug de parsing). Ainda **não confirmado** se é a API
  que não devolve esses 4 campos pra venda recente com esse
  token/escopo, ou se o dado realmente não existe cadastrado na Trier
  ainda pra esses itens (ex.: campo só fecha num batch noturno) —
  precisa abrir uma nota específica na Trier e ver se os campos
  aparecem preenchidos lá também.
  **Impacto medido em margem bruta (31/07/2026)**: pra julho/26,
  `vlr_custo_produto` e `vlr_custo_aquisicao` estão **100% nulos**
  (9.204 de 9.204 itens) — `valor_total_custo` é a única fonte de
  custo disponível pro `coalesce()` das views, não uma opção entre
  várias. Esse campo soma R$188.731,40, **~8% acima** do "Valor Custo"
  do relatório real "Vendas por Vendedor" da Trier (R$174.851,92) —
  margem bruta calculada sai 30,35% contra 34,53% real (conservadora,
  não inflada). Aplicada correção empírica de -8% (`* 0.92`) nas views
  de margem enquanto a causa raiz não é resolvida de vez — ver
  `supabase/migracao_correcao_custo.sql`.
  **[CAUSA RAIZ CONFIRMADA 01/08/2026]** A tela de configuração de
  relatório da Trier ("Seleção Custo") tem 4 critérios: Custo do
  Cadastro de Produtos, Custo de Aquisição, Valor Última Entrada e
  Valor Última Entrada Com ST. Comparando dois relatórios do mesmo dia
  (01/08/26) gerados 3 minutos um do outro: com o critério padrão o
  "Valor Custo" total deu R$1.842,34 (bate EXATO com `sum(valor_total_custo)`
  do nosso banco pro mesmo dia); com "Custo de Aquisição" selecionado,
  deu R$1.722,00 — diferente. Ou seja: `valor_total_custo` da API
  corresponde ao critério **padrão** da Trier (provavelmente "Custo do
  Cadastro de Produtos"), não a "Custo de Aquisição" — que é o que a
  farmácia prefere ver na margem. O campo que daria o número certo
  (`vlr_custo_aquisicao`) é exatamente o que vem `NULL` pra venda
  recente — não tem como pegar "Custo de Aquisição" direto da API hoje.
  A proporção entre os dois critérios varia por período (1722/1842,34
  ≈ 6,5% em 01/08, vs ~7,4% em julho/26 inteiro) — o fator -8% é uma
  aproximação razoável, não uma relação matemática fixa; esperar
  alguma imprecisão dia a dia. Continua pendência: perguntar pro
  suporte Trier se existe algum jeito de pedir "Custo de Aquisição"
  específico via API (parâmetro na chamada, ou outro endpoint) em vez
  de depender do critério padrão.
- **Pequena divergência de valor por vendedor, sem explicação
  confirmada** (31/07/2026): comparando com o relatório "Vendas por
  Vendedor" da Trier do mesmo dia, 5 de 6 vendedores bateram
  exatamente; Maryana ficou R$55,75 acima do relatório (R$880,87 vs
  R$825,12) — não dá pra confirmar se é venda nova entrando depois do
  relatório (mesmo padrão observado no dia anterior, onde a explicação
  se confirmou) porque `hora_emissao` está `NULL` (ver item acima),
  então não tem como comparar o horário da venda com o horário do
  relatório. Descartado como bug de duplicação (itens e nota batem 1:1,
  sem mistura de vendedor entre nota e item — conferido). Aceito como
  pendência por ora, não bloqueante.
- **[RESOLVIDO 31/07/2026] Dados fake de `supabase/seed_data.sql` no
  projeto real**: `seed_data.sql` tinha sido aplicado direto no projeto
  Supabase real no começo do projeto (pra popular tela sem dado de
  verdade ainda) e nunca foi limpo — coexistia silenciosamente com o
  dado real importado depois, porque o backfill só faz `upsert`, nunca
  `delete`. Achado comparando faturamento mensal de julho/26 com o
  relatório real da Trier: os vendedores fake 201/202 ("João
  Mendes"/"Camila Duarte") apareciam na nossa base com R$36.115,96 e 72
  notas que não existem na Trier. Limpo via `supabase/limpeza_dados_fake.sql`
  (vendedores, clientes, vendas+itens, metas, contas de Auth fake, e o
  catálogo/campanha de demonstração). Cuidado se for reaplicar
  `seed_data.sql` em ambiente de desenvolvimento: **nunca rodar contra o
  projeto real**, só contra um projeto Supabase separado.
- **Pendência não bloqueante — resíduo de ~1,4% no faturamento mensal**:
  depois de limpar o dado fake acima e corrigir a duplicação de item
  (item resolvido logo acima), o faturamento líquido de julho/26 ficou
  em R$271.698,96/4.494 notas contra R$267.046,20/4.440 notas do
  relatório real da Trier — uma diferença de R$4.652,76 (54 notas,
  1,4%). Hipóteses descartadas com diagnóstico real (não é achismo):
  timing do relatório (usuário confirmou que tirou o relatório depois
  de fechar a farmácia, então não é "relatório tirado mais cedo"),
  vendas canceladas, duplicata de nota, canal ifood/ecommerce, nota de
  origem (`numero_nota_origem`), `modelo_venda`, nota fiscal ausente,
  valores negativos/devolução. Não dá pra ir além só com os campos que
  sincronizamos — precisaria comparar número de nota específico contra
  a tela da Trier manualmente. Aceito como pendência por ora.
- **`venda_com_desconto`**: a API manda um valor numérico, a coluna no
  banco é `boolean`. O workflow faz um mapeamento provisório (ver
  `migracao_coletor.sql`, item 2) — perde a informação do valor real.
- **Produto `24766` (taxa de entrega)**: entra em `venda_itens` como um
  item qualquer. As views analíticas (`vw_metricas_vendedor_diario` etc.)
  ainda não sabem que esse código é especial — isso vai inflar
  itens-por-atendimento e pode distorcer margem em vendas com entrega.
  Não tratei isso no coletor de propósito (é decisão de camada
  analítica, não de ingestão) — precisa de ajuste nas views quando forem
  revisadas com dado real.
- **Sem paginação real no incremental de 15 min** (`sgf-incremental.n8n.json`
  continua fixo em página 0 — ver seção 4 acima). `backfill_periodo.js`
  já tem paginação real, mas é script à parte, não o coletor recorrente.

## Sugestão: workflow de treinamento diário do balconista (WhatsApp interno)

Ideia de workflow irmão do `mensagemGrupoFarmácia.json` (mesma arquitetura:
Schedule Trigger → busca o tema do dia numa tabela → AI Agent gera o texto →
formata pro WhatsApp → envia), mas apontando pra um grupo interno da equipe
em vez do grupo de clientes, com uma tabela de conteúdo própria (mesmos
campos de `conteúdo`: `data`, `engajamento`, `mensagem`) — ainda não
implementado, combinado gerar o SQL/JSON depois de validar os temas aqui.

Os 3 primeiros temas (dias 2, 4 e 6) não são genéricos — vieram de uma
análise real (08/2026) comparando, nos últimos 60 dias, os 5 vendedores com
menor ticket médio contra os de maior ticket (dado agregado, sem apontar
nome): itens por atendimento, mix de produto vendido (grupo/faturamento) e
% de vendas sem identificação de comprador (cadastro de CPF). Os três
formam um padrão único — atendimento mais raso, menos sugestão de item de
maior valor e menos rigor de cadastro — por isso entraram como prioridade
no treinamento em vez de tema aleatório.

| data | engajamento | mensagem |
|---|---|---|
| dia 1 | Abordagem inicial ao cliente | Explique como cumprimentar e identificar a necessidade do cliente nos primeiros 10 segundos, evitando o clássico "posso ajudar?" seco. Dê um roteiro alternativo de abertura. |
| dia 2 | O "e mais uma coisa": venda não acaba no que o cliente pediu | Dado real da farmácia: os vendedores com ticket médio mais baixo vendem em média 2,4–2,55 itens por atendimento, contra 2,9–3,3 dos de ticket mais alto — quase 1 item de diferença por venda. Ensine o hábito de sempre oferecer 1 complemento antes de fechar (ex: protetor labial com repelente, fio dental com escova, soro com antitérmico). |
| dia 3 | Genérico x similar x referência | Explique a diferença técnica entre os três e como oferecer o genérico sem soar como "empurrar o mais barato" — foco em bioequivalência e economia real pro cliente. |
| dia 4 | Controlado e uso contínuo também são ticket, não só burocracia | Dado real: os vendedores de melhor desempenho tiram ~20% do faturamento de produtos Controlados, contra ~6,6% dos de ticket mais baixo — que compensam vendendo proporcionalmente quase o dobro em perfumaria/itens de impulso. Ensine a perguntar ativamente "o(a) senhor(a) já está tomando algum controlado ou remédio de uso contínuo que precisa repor?" em vez de só vender o que foi pedido. |
| dia 5 | Venda de controlados (regras) | Reforce as exigências legais de receituário (retenção, validade, tipo de receita por classe) e como orientar o cliente que esquece a receita sem violar a norma. |
| dia 6 | Cadastrar o cliente é hábito, não só exigência do controlado | Dado real: vendedores com ticket mais baixo deixam de identificar o comprador (puxar o cadastro/CPF) em 47% das vendas, contra 38% dos de melhor desempenho — e isso não é só compliance, é a própria farmácia perdendo a chance de reativar esse cliente depois. Reforce: SEMPRE puxar o cliente do sistema pelo nome, mesmo quando o produto não é controlado. |
| dia 7 | Escuta ativa com cliente idoso | Dicas de comunicação com público idoso: fala pausada, confirmar entendimento da posologia, checar se tem alguém que administra o medicamento em casa. |
| dia 8 | Armazenamento e validade | Como checar validade no ato da venda, sinais de produto avariado, e o que fazer com produto próximo do vencimento na prateleira. |
| dia 9 | Interações medicamentosas simples | Alertas comuns que o balconista deve saber sinalizar ao farmacêutico (ex: anticoagulante + AAS, antibiótico + álcool) — quando escalar, não diagnosticar. |
| dia 10 | Objeção "tá caro" | Roteiro de resposta a reclamação de preço sem desmerecer a farmácia nem empurrar desconto automático — destacar programa de fidelidade/genérico. |
| dia 11 | Perguntas que identificam sintomas | Perguntas seguras pra entender queixa (dor, febre, tempo de sintoma) sem invadir o papel do farmacêutico/médico. |
| dia 12 | Fidelização e recompra | Como sugerir cadastro no programa de pontos e follow-up de medicamento de uso contínuo (ex: "sua caixa deve estar acabando"). |
| dia 13 | Postura em reclamação | Como lidar com cliente insatisfeito sem levar pro pessoal — validar a queixa, oferecer solução, escalar se necessário. |
| dia 14 | Perfumaria como venda casada, não como venda principal | Diferenças básicas entre linhas (hidratante, protetor, anti-idade) pra indicar com segurança. Perfumaria continua bem-vinda — o problema não é vender, é vender SÓ isso quando dava pra oferecer o item de uso contínuo também (ver dia 4). |
| dia 15 | Organização de fila e prioridade | Boas práticas pra triar quem está com pressa/mal-estar/receita simples vs. atendimento mais demorado. |
| dia 16 | Sigilo e discrição | Como tratar assuntos sensíveis (teste de gravidez, DSTs, saúde mental) com discrição no balcão. |
| dia 17 | Meta e indicadores de verdade | Explique os 3 números que a farmácia acompanha e por que eles importam: itens por atendimento (venda casada), % de venda com cliente identificado (cadastro) e mix de controlado/uso contínuo (ticket) — não é cobrança, é o que separa quem vende mais de quem vende menos, com dado real da própria equipe. |

## Chat WhatsApp no app (30/11/2026) — etapa 1: texto

Arquivos: `supabase/migracao_chat_whatsapp.sql`, `chat_whatsapp_receber.n8n.json`,
`chat_whatsapp_enviar.n8n.json` e, no app, `ChatScreen`.

Regra: só se responde. A conversa nasce de mensagem do cliente e o envio fecha
`chat_config.dias_resposta` dias (30) depois da última mensagem dele. Quem
garante é o banco, não a tela. Todos veem e atendem todas as conversas; o
responsável é só etiqueta.

### Instalação, nesta ordem

1. **Instância:** "Farmacia Principal" (sem acento; é o valor de
   `chat_config.instancia`). Até 02/12/2026 o chat usava "Assis Rubens", que
   continua sendo a dos relatórios em grupo e a de `evolution_verificar_whatsapp`.
   A migração ainda preenche "Assis Rubens" quando `instancia` está vazia:
   numa instalação nova, ajustar com
   `update chat_config set instancia = 'Farmacia Principal' where id = 1;`.
   Servidor atual: Evolution 2.3.8 (v2, formato usado nos workflows).
2. **Migração:** rodar `supabase/migracao_chat_whatsapp.sql` no SQL Editor.
3. **n8n:** criar a credencial Header Auth `Chat Webhook Secret` (Name
   `x-chat-secret`, Value = segredo longo e aleatório), importar os dois
   workflows e reapontar as credenciais. A chave em `Header Auth Evolution`
   precisa ter acesso à instância "Farmacia Principal". Ativar os dois.
4. **Configuração**, no SQL Editor (nunca no repo). A instância já vem
   preenchida pela migração; faltam o endereço e o segredo do n8n:

   ```sql
   update chat_segredos set
     n8n_url = 'https://automacao-n8n.xwew8a.easypanel.host/webhook/chat-whatsapp-enviar',
     n8n_segredo = 'O_MESMO_SEGREDO';
   ```

5. **Webhook da Evolution.** Antes, consultar `GET /webhook/find/Farmacia%20Principal`
   (header `apikey`): a Evolution guarda um webhook por instância e o `set`
   SUBSTITUI o atual. Se já houver um em uso, parar e decidir como repassar os
   eventos aos dois. Se não houver: `POST /webhook/set/Farmacia%20Principal`, com o
   header `apikey`:

   ```json
   {
     "webhook": {
       "enabled": true,
       "url": "https://automacao-n8n.xwew8a.easypanel.host/webhook/chat-whatsapp-receber",
       "headers": { "x-chat-secret": "O_MESMO_SEGREDO" },
       "byEvents": false,
       "base64": false,
       "events": ["MESSAGES_UPSERT", "MESSAGES_UPDATE", "CONNECTION_UPDATE"]
     }
   }
   ```

   Na Evolution entra SÓ o endereço "receber"; o "enviar" é chamado pelo
   Supabase (passo 4). Usar `/webhook/`, nunca `/webhook-test/` (só vale com
   "Listen for test event" aberto). Se a tela da Evolution não tiver campo de
   headers, configurar pela API: sem o `x-chat-secret` o n8n recusa (403).

   Alternativa sem manusear a chave: importar `chat_whatsapp_ligar_webhook.n8n.json`
   e executar à mão. Ele usa a credencial "Evolution Assis", para se já houver outro webhook
   em uso e mostra o resultado no nó `Resumo`. Não publicar.

6. **Teste:** mandar "oi" de outro celular → aparece na Fila → responder pelo
   app → conferir os tiques até "lida".
7. **Publicar** o app (site + OTA). Não precisa de APK novo nesta etapa.

### Etapa 2: voz, foto e arquivos (30/11/2026)

Envia voz, foto (JPG/PNG) e PDF; abre voz, foto, vídeo, documento e figurinha
recebidos. Até 16 MB por arquivo, no bucket privado `chat`.

1. Rodar `supabase/migracao_chat_midia.sql` (depois dela, não rodar mais a
   `migracao_chat_whatsapp.sql`: ela mesma recusa).
2. n8n: importar `chat_whatsapp_midia.n8n.json` (baixa o que chega) e
   `chat_whatsapp_enviar.n8n.json` (despublicar e apagar o "Enviar" antigo
   antes), conferir as credenciais e publicar os dois. O "Receber" e o webhook
   da Evolution não mudam. Se o "Enviar" em uso já for o da etapa 2, basta
   apagar nele o nó `Reivindicar mídias`.
   - `Supabase account` (tipo Supabase API) precisa ser do projeto
     `ggzuchqfepjbsyadfcnk` e usar a chave `service_role`.
3. Site: só publicar. Celular: voz e PDF exigem APK novo (`expo-audio`,
   `expo-document-picker`, `expo-image`, `expo-image-manipulator`); no APK antigo esses botões não aparecem e o resto
   funciona por OTA.

Duração do áudio que chega (02/12/2026): o "Normalizar evento" do Receber manda
`segundos` (`audioMessage.seconds`) e `chat_processar_eventos` grava em
`midia_segundos` (versão de `migracao_chat_distribuicao.sql`). Áudio anterior
fica sem duração até tocar.

Voz do Android é gravada em AAC ADTS de propósito (ver `app/src/lib/audioChat.ts`).
Se o recebido ficar "não pôde ser carregado", ver a resposta do nó `Baixar da
Evolution`: o erro `reading 'ephemeralMessage'` sugere que a Evolution não achou a
mensagem guardada (conferir `DATABASE_SAVE_DATA_NEW_MESSAGE=true` nela).
Arquivos com mais de 90 dias são apagados à noite (`migracao_chat_limpeza.sql` +
`chat_whatsapp_limpeza.n8n.json`); a mensagem fica.

Carregamento (otimizado 30/11/2026): links temporários pedidos em lote e
reaproveitados por 50 min (`lib/midiaChat.ts`); tempo real busca só a linha que
mudou; envio aparece na hora e não duplica em nova tentativa
(`lib/enviosChat.ts`); foto reduzida para 1600 px; no Android, cache em disco
pelo caminho do arquivo (apagado no logout e a cada 7 dias). O `cache-control`
no nó `Guardar no Storage` é necessário: sem ele o Supabase assume `no-cache`.

### Alerta de mensagem não respondida (30/11/2026)

Aos 5 minutos sem resposta (`chat_config.alerta_min`), com a loja aberta:
push (responsável ou, na fila, quem está "em atendimento"; se ninguém ligou,
todos os vendedores; gestor aos 10 min) e faixa vermelha + som no app.

1. Rodar `supabase/migracao_chat_alertas.sql`.
2. Rodar `supabase/migracao_chat_performance.sql`: horário 7:30-22h (domingo até
   21h), gestor aos 10 min e "Estou em atendimento". Feriados: `chat_dias_fechados`.
3. Importar `chat_whatsapp_alertas.n8n.json`, conferir `Supabase Postgres` e publicar.

Resolver ou responder para o relógio; figurinha sozinha não inicia; envio que
falhou não conta como resposta. `chat_esperas` e `chat_eventos` guardam o
histórico para a aba de performance.

### Performance no WhatsApp (30/11/2026)

Fica dentro do Relatório mensal (`ChatPerformance`), abaixo do que já existia;
dados de `chat_performance()`. O resumo das 22:20 usa `chat_resumo_dia(dia)`: no
workflow "Performance do dia", a consulta ganha a coluna `resumo_whatsapp` e o nó
"Montar mensagem" anexa o texto no fim.

`supabase/migracao_relatorio_mensal_tempo.sql` dá mais tempo ao cálculo do mês
(erro ocasional do Relatório mensal). Vendedor não chama mais as métricas do
gestor: no Relatório mensal, vê só o próprio WhatsApp e o da loja.

### Distribuição das conversas (02/12/2026)

Pedido dos vendedores. Recebe conversa quem é **vendedor** e está com
"Estou em atendimento" ligado; o gestor fica de fora.

- **A vez:** quem tem menos clientes esperando resposta; no empate, quem
  recebeu há mais tempo (rodízio). Push na hora para quem recebeu.
- **Cliente que volta:** fica com o último vendedor dele, se estiver ativo.
- **Sem resposta em 3 min** (`chat_config.repasse_min`): passa para o próximo
  ativo que ainda não teve essa espera. Quando todos já tiveram, fica com o
  último e seguem os alertas de 5 e 10 min. Vale para toda mensagem do cliente
  sem resposta, não só o primeiro contato.
- **Desligou o botão ou saiu do app:** as conversas em andamento (esperando
  resposta ou com mensagem hoje) vão para os ativos; sem ninguém, para a fila.
- **Ligou o botão:** puxa o que está na fila esperando resposta.
- **Passar adiante** (antes "Devolver à fila"): vai para outro ativo; sem
  ninguém, fila.
- Todos continuam vendo e respondendo tudo; o vendedor abre em "Minhas".
- Conversa assumida pelo gestor não é redistribuída.

Instalar: rodar `supabase/migracao_chat_distribuicao.sql` (depois da de
performance) e publicar o app (OTA). Não muda nada no n8n: o repasse roda dentro
de `chat_alertas_espera()`, que o workflow de alertas já chama a cada minuto, e o
push sai do banco direto para o Expo (pg_net).

Desligar sem desfazer: `update chat_config set distribuir = false where id = 1;`
Outro prazo de repasse: `update chat_config set repasse_min = 5 where id = 1;`
(`null` = sem repasse).

Performance: grupo "Distribuição" no Relatório mensal (recebidas, repassadas
sem resposta, % que ficou) e 📥/↪️ por vendedor no resumo das 22:20.

### Painel do cliente (02/12/2026)

Com a conversa vinculada ao cadastro: resumo (última compra, valor e número
de compras em 6 meses, este mês, carteira), próximas compras prováveis (uso
contínuo + o que combina) e as últimas compras por venda. Venda cancelada não
entra. No PC com tela de 1200 px ou mais fica numa coluna à direita; no
celular, tocar no nome do cliente (ou no ícone ao lado) abre a ficha. Só app
(`components/PainelClienteChat.tsx`, `getPainelClienteChat`): sem migração e
sem n8n; lê as mesmas views das telas de clientes.

### Transcrição dos áudios, só para análise (02/12/2026)

Decisão do usuário: transcrever para avaliar o atendimento, **sem mostrar no
chat** por enquanto. O texto fica em `chat_transcricoes`, sem acesso pelo app.
Entram áudios recebidos e enviados que estão no Storage (os antigos também, até
90 dias), menos envio que falhou e conversa "Não é atendimento".

1. Rodar `supabase/migracao_chat_transcricao.sql`.
2. n8n: importar `chat_whatsapp_transcricao.n8n.json`, conferir as credenciais
   ("Supabase Postgres", "Supabase account", "OpenAi account") e publicar.
3. Depois de 5 a 10 min: `select status, count(*) from chat_transcricoes group by status;`
   (outras consultas no fim do SQL).

Modelo: `MODELO` no nó "Preparar envio" (`gpt-4o-mini-transcribe`; alternativa
`whisper-1`). Até 3 tentativas por áudio; falha da OpenAI (chave, limite, fora
do ar) não gasta tentativa. A voz gravada pelo app no Android é AAC sem
extensão que a OpenAI aceite e vai como `.m4a`: se esses áudios falharem com
"Invalid file format", a saída é pedir à Evolution a versão convertida.

### Responder em cima de uma mensagem (03/12/2026)

Como no WhatsApp: no celular, arrastar o balão para a direita; no PC, passar o
mouse e clicar na setinha ao lado. Aparece "Respondendo a ..." acima do campo
(X ou Esc cancela) e a mensagem, o áudio ou o arquivo seguinte sai citando a
outra. Quando o cliente responde em cima de uma mensagem, o balão dele mostra a
citada; tocar na citação leva até a original.

1. Rodar `supabase/migracao_chat_responder.sql` (o app antigo continua
   enviando normal).
2. n8n "Receber", nó **Normalizar evento**: colar a função `citacao` antes de
   `const STATUS = {` e a linha `...citacao(d, m, jids),` logo depois de
   `segundos:` (ver `chat_whatsapp_receber.n8n.json`).
3. n8n "Enviar": no **Enviar texto (Evolution)**, o JSON do corpo ganha o
   `quoted`; no **Montar envio**, a constante `citar` e `...citar` nos dois
   corpos (ver `chat_whatsapp_enviar.n8n.json`). Editar à mão, sem reimportar.
4. Publicar o app (site + OTA). Sem APK novo: só usa recursos do React Native.

Citada que ainda não saiu pelo WhatsApp (sem `wa_id`) sai sem citar. Citada
anterior ao chat aparece com a prévia que o próprio WhatsApp manda, sem o toque
que leva até ela.

### Respostas rápidas com "/" (05/12/2026)

No campo da conversa, digitar `/` abre uma lista logo acima do campo, que filtra
a cada letra (`/ob` → "Obrigado, foi um prazer te atender."). Enter, Tab ou um
toque põe o texto no campo **sem enviar**; setas escolhem e Esc fecha (no PC). O
botão ⚡ ao lado do clipe abre a mesma lista (útil no celular). Mandar só `/ob`
pelo botão de enviar não manda o atalho: troca pelo texto, para conferir.

- **Da loja:** o gestor cadastra (ligando "Para toda a loja"); todos usam.
- **Pessoais:** cada um cadastra as suas (ex.: `/wanessa`); só a pessoa vê.
- `{cliente}` vira o primeiro nome do cliente e `{vendedor}` o de quem atende.
- Cadastro: "Gerenciar respostas rápidas", no pé da lista do `/`.

Instalar: rodar `supabase/migracao_chat_respostas_rapidas.sql` e publicar o app
(OTA). Sem n8n. Já cria a `/ob` da loja.

### Fotos dos clientes (05/12/2026)

A foto do WhatsApp aparece na lista e no cabeçalho da conversa, "como o Gmail":
o app pede na hora, só das conversas que estão na tela, e guarda no aparelho
por 24 h (o link do WhatsApp vence em poucos dias; se não abrir, pede outro).
Nada vai para o banco; o logout apaga. Sem foto ou foto escondida: a inicial.

Quem consulta a Evolution é a função `supabase/functions/chat-foto` do
Supabase, para a chave não ficar no app. Ela usa o login de quem pediu (a RLS
vale) e faz no máximo 3 consultas ao WhatsApp ao mesmo tempo.

Instalar (uma vez):
1. Supabase > Edge Functions > Deploy a new function > Via Editor. Nome
   `chat-foto`, colar `supabase/functions/chat-foto/index.ts`, deixar
   "Verify JWT" ligado e publicar.
2. Edge Functions > Secrets: `EVOLUTION_URL` =
   `https://automacao-evolution-api.xwew8a.easypanel.host` e `EVOLUTION_KEY` =
   o token da instância "Farmacia Principal" (Evolution Manager > instância >
   API Key). Se a instância for recriada, o token muda: atualizar aqui.
3. Publicar o app (OTA).

Sem a função (ou com a Evolution fora), fica a inicial e o app tenta de novo
a cada 10 min. Testar: abrir o chat no PC, F12 > Network, filtrar `chat-foto`;
a resposta traz `{"fotos": {"id": "https://pps.whatsapp.net/..." ou null}}`.

### Editar e apagar mensagem enviada (08/12/2026)

Até **10 minutos** depois do envio, **qualquer pessoa** da equipe pode editar
(só texto) ou apagar para todos (texto, foto, áudio, PDF) uma mensagem que a
loja enviou. No PC: passar o mouse no balão → lápis ou lixeira. No celular:
segurar o balão → Editar / Apagar. Ao editar, o texto vai para o campo
("Editando mensagem"; X ou Esc cancela e devolve o que estava escrito).

- O balão muda na hora; "atualizando no WhatsApp…" até a Evolution confirmar.
  Se o WhatsApp recusar, o balão **volta** ao que era e mostra o motivo.
- Editada: "Editada" no rodapé. Apagada: "Mensagem apagada" (o cliente vê
  "Esta mensagem foi apagada").
- O texto anterior fica em `chat_acoes`, que só o **gestor** lê: para ele, o
  balão apagado mostra "Original: ..." e tocar em "Editada" mostra o texto de
  antes.
- Mensagem que ainda não saiu muda só no banco (não vira "Editada").

Instalar, nesta ordem:
1. Rodar `supabase/migracao_chat_editar_apagar.sql`. Depois conferir
   `select n8n_url_acoes from chat_segredos;`: deve ser a URL do Enviar
   terminando em `/chat-whatsapp-acoes`.
2. n8n: criar um workflow **novo e vazio** e importar
   `coletor/chat_whatsapp_editar_apagar.n8n.json`. Conferir as credenciais de
   cada nó: **Aviso do banco** = "Chat Webhook Secret" (a mesma do Enviar),
   **Postgres** = "Postgres account", **Evolution** = "Evolution API". Ativar.
   Teste rápido: um POST sem o segredo na URL do webhook deve dar 403.
3. Publicar o app (site + OTA). Sem APK novo.

O "Receber" não muda: ele já ignora o eco da edição e do apagamento.
Diagnóstico: `select * from chat_acoes order by id desc limit 20;` (status
`falhou` traz o erro da Evolution).

### Se algo não funcionar

- Não chega: workflow "Receber" ativo? `chat_config.instancia` idêntica ao nome
  na Evolution (maiúsculas e espaços contam)? O segredo é o mesmo nos dois lados?
  Ver as Executions do "Receber" (só as com erro ficam guardadas). Entre 02/12 às
  15:54 e 03/12/2026, uma edição à mão no nó "Normalizar evento" apagou a `}`
  que fecha o `for` (SyntaxError "Unexpected token ')'"), e tudo o que chegou se
  perdeu. Ao editar esse nó no n8n, trazer a mudança para
  `chat_whatsapp_receber.n8n.json`.
- Separar banco de n8n sem gravar nada: rodar no SQL Editor
  `chat_processar_eventos()` com uma mensagem de teste dentro de um `do $$`
  que termina em `raise exception` (o erro final desfaz tudo e não sai push).
  Se o banco aceitar, o defeito está no n8n ou na Evolution.
- Não sai na hora, mas sai em até 1 min: conferir `chat_segredos` e
  `select * from net._http_response order by created desc limit 5;`
- Erro no balão: o texto vem do nó "Interpretar resposta" do workflow "Enviar".
- Execuções com sucesso não ficam no histórico do n8n (LGPD). Para depurar,
  ligar temporariamente em Settings do workflow.
