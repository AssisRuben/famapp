// ============================================================
// ASSISTENTE DE PROMOÇÕES (21/12/2026) — kits (leve N, combo) e, desde
// 21/12/2026, promoções de produto isolado, cada um com o seu desconto.
//
// O gestor conversa, o modelo (OpenAI, via função agente-kits) decide o
// que fazer e pede FERRAMENTAS; quem executa as ferramentas é este
// arquivo, com o login do gestor e o mesmo cálculo do resto do app
// (lib/kits.ts). Regras que não dependem do modelo obedecer:
//   - preço e margem: sempre calculados aqui, nunca pelo modelo;
//   - piso de margem: oferta abaixo é recusada na montagem E de novo ao
//     salvar (o modelo não tem ferramenta pra mudar o piso);
//   - produto sem custo cadastrado não entra (não dá pra garantir piso);
//   - salvar sempre como PROPOSTA (decisão do usuário, 21/12/2026) — vai
//     pra aprovação em Campanhas, igual ao motor.
// ============================================================
import { repository } from '../data';
import {
  Campanha,
  FerramentaAgente,
  MensagemAgente,
  Profile,
  ProdutoComVenda,
  RegraAgente,
  TipoPrecificacaoKit,
} from '../types/domain';
import { todayISO } from './format';
import { MACRO_GRUPO_LABEL, macroGrupoDoProduto, MacroGrupo, ORDEM_MACRO_GRUPOS } from './macroGrupo';
import {
  calcularKit,
  campanhaProdutoDe,
  descricaoKitRascunho,
  KitRascunho,
  kitMultiDe,
  ProdutoKitRascunho,
  problemasDoKit,
  RascunhoCampanha,
  rascunhoVazio,
  round2,
  TipoKitRascunho,
} from './kitsRascunho';

// ---------- ferramentas ----------

const CATEGORIAS = ORDEM_MACRO_GRUPOS as string[];

export const FERRAMENTAS_AGENTE: FerramentaAgente[] = [
  {
    type: 'function',
    function: {
      name: 'buscar_produtos',
      description:
        'Busca produtos no catálogo da farmácia por nome (os nomes do Trier são ABREVIADOS: tente abreviações, ex. "ABS" absorvente, "SAB LIQ" sabonete líquido, "FRAL" fralda, "DIP" dipirona) ou pelo código. Devolve preço praticado, custo, margem atual, estoque e venda de 30 dias.',
      parameters: {
        type: 'object',
        properties: {
          termo: { type: 'string', description: 'Palavras do nome (todas precisam aparecer) ou o código do produto.' },
          limite: { type: 'integer', description: 'Máximo de resultados (padrão 12, máximo 25).' },
        },
        required: ['termo'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'sugerir_combos',
      description:
        'Pares de produtos DIFERENTES que os clientes já compram juntos (venda real dos últimos 120 dias), dentro de uma categoria. Base para kits "combo".',
      parameters: {
        type: 'object',
        properties: { categoria: { type: 'string', enum: CATEGORIAS } },
        required: ['categoria'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'sugerir_leve_mais',
      description:
        'Produtos que vendem bem numa categoria e têm margem para kit do MESMO produto (ex.: leve 3 pague 2). Informa até onde dá pra ir no piso.',
      parameters: {
        type: 'object',
        properties: {
          categoria: { type: 'string', enum: CATEGORIAS },
          quantidade: { type: 'integer', description: 'Unidades por kit (padrão 3).' },
        },
        required: ['categoria'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'sugerir_promocoes',
      description:
        'Produtos candidatos a PROMOÇÃO DE PRODUTO ISOLADO (desconto na unidade), já sem os que estão em campanha valendo. Para cada um: desconto sugerido sustentável (até o desconto alvo, sem passar do piso) e desconto máximo no piso.',
      parameters: {
        type: 'object',
        properties: {
          categoria: { type: 'string', enum: CATEGORIAS, description: 'Opcional: só essa categoria.' },
          modo: {
            type: 'string',
            enum: ['popularidade', 'liquidacao'],
            description: 'popularidade (padrão): quem já vende bem. liquidacao: estoque parado, para desencalhar.',
          },
          desconto_alvo: { type: 'number', description: 'Desconto desejado em % (padrão 15). O sugerido nunca passa do piso.' },
          limite: { type: 'integer', description: 'Máximo de produtos (padrão 15, máximo 30).' },
        },
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'montar_promocoes',
      description:
        'Cria, altera (passando id) ou só simula promoções de PRODUTO ISOLADO — 1 unidade com desconto, cada produto com o seu desconto. Aceita vários produtos de uma vez. O app calcula preço e margem de cada um e RECUSA o que ficar abaixo do piso (os outros entram).',
      parameters: {
        type: 'object',
        properties: {
          itens: {
            type: 'array',
            items: {
              type: 'object',
              properties: {
                id: { type: 'string', description: 'Id de uma promoção do rascunho para substituir. Omitir para criar.' },
                codigo: { type: 'integer' },
                tipo_preco: {
                  type: 'string',
                  enum: ['percentual', 'preco_fixo'],
                  description: 'percentual: % de desconto na unidade. preco_fixo: preço promocional da unidade em R$ (ex.: 19.90).',
                },
                valor: { type: 'number', description: '% (0-99) ou R$ da unidade.' },
                nome_cartaz: { type: 'string', description: 'Nome legível para o cartaz, sem abreviação. Até 60 caracteres.' },
                cartazes: { type: 'integer', description: 'Quantos cartazes imprimir (padrão 1).' },
              },
              required: ['codigo', 'tipo_preco', 'valor'],
            },
          },
          apenas_simular: { type: 'boolean', description: 'true = só calcula, não mexe no rascunho.' },
        },
        required: ['itens'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'montar_kit',
      description:
        'Cria, altera (passando id) ou só simula (apenas_simular=true) um KIT (leve N do mesmo produto ou combo). Para desconto num produto isolado use montar_promocoes. O app calcula preço e margem e RECUSA kit abaixo do piso, devolvendo o preço mínimo e o desconto máximo permitidos.',
      parameters: {
        type: 'object',
        properties: {
          id: { type: 'string', description: 'Id de um kit do rascunho para substituir. Omitir para criar.' },
          tipo: {
            type: 'string',
            enum: ['mesmo_item', 'combo'],
            description: 'mesmo_item: 1 produto, N unidades. combo: 2 a 5 produtos diferentes.',
          },
          produtos: {
            type: 'array',
            items: {
              type: 'object',
              properties: { codigo: { type: 'integer' }, quantidade: { type: 'integer' } },
              required: ['codigo', 'quantidade'],
            },
          },
          tipo_preco: {
            type: 'string',
            enum: ['percentual', 'preco_fixo'],
            description:
              'percentual: no mesmo_item é o % de desconto SÓ NA ÚLTIMA unidade (100 = compre N pague N-1); no combo é % sobre o total. preco_fixo: preço em R$ do kit inteiro.',
          },
          valor: { type: 'number', description: '% (0-100) ou R$ do kit inteiro.' },
          nome_cartaz: {
            type: 'string',
            description: 'Nome legível para o cartaz, sem abreviação, com tamanho/quantidade (ex.: "Absorvente Diana Max Noturno com abas 8 un"). Até 60 caracteres.',
          },
          cartazes: { type: 'integer', description: 'Quantos cartazes imprimir (padrão 1).' },
          apenas_simular: { type: 'boolean', description: 'true = só calcula, não mexe no rascunho.' },
        },
        required: ['tipo', 'produtos', 'tipo_preco', 'valor'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'remover_kit',
      description: 'Tira um item do rascunho pelo id (kit "k…" ou promoção de produto isolado "p…").',
      parameters: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
    },
  },
  {
    type: 'function',
    function: {
      name: 'definir_campanha',
      description: 'Define nome e/ou validade (AAAA-MM-DD) da campanha do rascunho.',
      parameters: {
        type: 'object',
        properties: {
          nome: { type: 'string' },
          data_inicio: { type: 'string', description: 'AAAA-MM-DD' },
          data_fim: { type: 'string', description: 'AAAA-MM-DD' },
        },
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'guardar_regra',
      description:
        'Guarda (ou altera, passando id) uma REGRA DA CASA: preferência permanente do gestor que vale em toda conversa futura. Só chame quando o gestor pediu para guardar/lembrar ou confirmou que quer guardar.',
      parameters: {
        type: 'object',
        properties: {
          texto: { type: 'string', description: 'A regra em uma frase clara e curta (até 300 caracteres), ex.: "Genérico: desconto máximo de 15%."' },
          id: { type: 'string', description: 'Id de uma regra existente para substituir o texto. Omitir para criar.' },
        },
        required: ['texto'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'remover_regra',
      description: 'Apaga uma regra da casa pelo id. Só quando o gestor pediu.',
      parameters: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
    },
  },
  {
    type: 'function',
    function: {
      name: 'salvar_proposta',
      description:
        'Salva o rascunho como PROPOSTA de campanha (vai para aprovação em Campanhas). Só chame depois que o gestor confirmou explicitamente nesta conversa.',
      parameters: { type: 'object', properties: {} },
    },
  },
];

export interface ContextoAgente {
  profile: Profile;
  piso: number;
  obterCatalogo: () => Promise<ProdutoComVenda[]>;
  // Regras da casa (todas, ativas e pausadas). null = tabela ainda não
  // existe: o assistente funciona, só não guarda regra.
  regras: RegraAgente[] | null;
}

export interface ResultadoFerramenta {
  resultado: unknown;
  rascunho: RascunhoCampanha;
  salva?: Campanha;
  // Lista nova de regras quando a ferramenta mexeu nelas.
  regras?: RegraAgente[];
}

// Teto de regras ativas que entram nas instruções (cada uma até 300
// caracteres) — passa disso, o gestor precisa pausar ou apagar alguma.
export const MAX_REGRAS_ATIVAS = 40;

function semAcento(texto: string): string {
  return texto
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toUpperCase();
}

function precoDe(item: ProdutoComVenda): number {
  return item.produto.precoPraticado ?? item.produto.precoVenda;
}

function resumoProduto(item: ProdutoComVenda) {
  const preco = precoDe(item);
  const custo = item.produto.custoMedio;
  const macro = macroGrupoDoProduto(item.produto.grupo);
  return {
    codigo: item.produto.codigo,
    nome: item.produto.nome,
    categoria: macro ? MACRO_GRUPO_LABEL[macro] : item.produto.grupo ?? '',
    preco: round2(preco),
    preco_tabela: round2(item.produto.precoVenda),
    custo: round2(custo),
    margem_atual_pct: preco > 0 && custo > 0 ? round2(((preco - custo) / preco) * 100) : null,
    estoque: item.produto.estoqueAtual,
    vendidos_30d: item.quantidadeVendida30d,
  };
}

function resumoKit(kit: KitRascunho, rascunho: RascunhoCampanha, piso: number) {
  const c = calcularKit(kit, piso);
  return {
    id: kit.id,
    tipo: kit.tipo,
    produtos: kit.produtos.map((p) => ({ codigo: p.codigo, nome: p.nome, quantidade: p.quantidade, estoque: p.estoque })),
    oferta: descricaoKitRascunho(kit, rascunho),
    nome_cartaz: kit.nomeCartaz,
    preco_normal: c.precoNormal,
    preco_oferta: c.precoKit,
    custo: c.custo,
    lucro: c.lucro,
    margem_pct: c.margemPct,
    desconto_pct: c.descontoPct,
    cartazes: kit.quantidadeCartazes,
  };
}

export function resumoRascunho(rascunho: RascunhoCampanha, piso: number) {
  return {
    nome: rascunho.nome || null,
    data_inicio: rascunho.dataInicio,
    data_fim: rascunho.dataFim,
    itens: rascunho.kits.map((k) => resumoKit(k, rascunho, piso)),
  };
}

function produtoDoRascunho(item: ProdutoComVenda, quantidade: number): ProdutoKitRascunho {
  return {
    codigo: item.produto.codigo,
    nome: item.produto.nome,
    codigoBarras: item.produto.codigoBarras,
    quantidade,
    precoRegular: round2(precoDe(item)),
    custoMedio: item.produto.custoMedio,
    estoque: item.produto.estoqueAtual,
  };
}

// campanha_produtos tem uma linha por produto: o mesmo produto não pode
// ter duas ofertas "de um produto só" (promoção isolada ou leve N) na
// mesma campanha. Combo fica em tabela própria e não conflita.
function conflitoProduto(rascunho: RascunhoCampanha, kit: KitRascunho): string | null {
  if (kit.tipo === 'combo') return null;
  const codigo = kit.produtos[0]?.codigo;
  const repetido = rascunho.kits.find((k) => k.id !== kit.id && k.tipo !== 'combo' && k.produtos[0]?.codigo === codigo);
  if (!repetido) return null;
  return `Esse produto já tem ${repetido.tipo === 'unitario' ? 'uma promoção' : 'um kit "mesmo item"'} no rascunho (${repetido.id}). Altere aquele (passando o id) ou remova antes — o mesmo produto não pode ter duas ofertas na mesma campanha.`;
}

function lerArgs(json: string): Record<string, any> {
  try {
    const args = JSON.parse(json || '{}');
    return args && typeof args === 'object' ? args : {};
  } catch {
    throw new Error('Argumentos inválidos (JSON malformado).');
  }
}

function categoriaValida(valor: unknown): MacroGrupo {
  if (typeof valor !== 'string' || !CATEGORIAS.includes(valor)) {
    throw new Error(`Categoria inválida. Use uma de: ${CATEGORIAS.join(', ')}.`);
  }
  return valor as MacroGrupo;
}

const ISO = /^\d{4}-\d{2}-\d{2}$/;

export async function executarFerramenta(
  nome: string,
  argumentosJson: string,
  rascunho: RascunhoCampanha,
  ctx: ContextoAgente
): Promise<ResultadoFerramenta> {
  const args = lerArgs(argumentosJson);
  const piso = ctx.piso;

  switch (nome) {
    case 'buscar_produtos': {
      const catalogo = await ctx.obterCatalogo();
      const termo = String(args.termo ?? '').trim();
      const limite = Math.min(25, Math.max(1, Number(args.limite) || 12));
      if (!termo) return { resultado: { ok: false, erro: 'Informe o termo.' }, rascunho };
      const codigo = /^\d+$/.test(termo) ? Number(termo) : null;
      const palavras = semAcento(termo).split(/\s+/).filter(Boolean);
      const achados = catalogo
        .filter((item) =>
          codigo !== null ? item.produto.codigo === codigo : palavras.every((p) => semAcento(item.produto.nome).includes(p))
        )
        .sort((a, b) => b.quantidadeVendida30d - a.quantidadeVendida30d);
      return {
        resultado: {
          ok: true,
          total_encontrado: achados.length,
          produtos: achados.slice(0, limite).map(resumoProduto),
          dica: achados.length === 0 ? 'Nada encontrado: tente menos palavras ou abreviações do Trier.' : undefined,
        },
        rascunho,
      };
    }

    case 'sugerir_combos': {
      const macroGrupo = categoriaValida(args.categoria);
      const pares = await repository.sugerirParesAfinidade(ctx.profile, { macroGrupo });
      const catalogo = await ctx.obterCatalogo();
      const porCodigo = new Map(catalogo.map((c) => [c.produto.codigo, c]));
      return {
        resultado: {
          ok: true,
          pares: pares.slice(0, 12).map((par) => {
            const normal = par.precoRegularSeed + par.precoRegularParceiro;
            const custo = par.custoMedioSeed + par.custoMedioParceiro;
            const minimo = Math.ceil((custo / (1 - piso / 100)) * 100) / 100;
            return {
              produto_1: { codigo: par.codigoProdutoSeed, nome: par.nomeProdutoSeed, preco: round2(par.precoRegularSeed), custo: round2(par.custoMedioSeed), estoque: porCodigo.get(par.codigoProdutoSeed)?.produto.estoqueAtual ?? null },
              produto_2: { codigo: par.codigoProdutoParceiro, nome: par.nomeProdutoParceiro, preco: round2(par.precoRegularParceiro), custo: round2(par.custoMedioParceiro), estoque: porCodigo.get(par.codigoProdutoParceiro)?.produto.estoqueAtual ?? null },
              vendas_juntos: par.coOcorrencias,
              lift: round2(par.lift),
              preco_normal_juntos: round2(normal),
              preco_minimo_no_piso: minimo,
              desconto_maximo_no_piso_pct: normal > 0 ? Math.max(0, Math.floor(((normal - minimo) / normal) * 10000) / 100) : 0,
            };
          }),
        },
        rascunho,
      };
    }

    case 'sugerir_leve_mais': {
      const macroGrupo = categoriaValida(args.categoria);
      const quantidade = Math.min(12, Math.max(2, Math.round(Number(args.quantidade) || 3)));
      const sugestoes = await repository.sugerirProdutosCampanha(ctx.profile, {
        margemMinimaPct: piso,
        descontoAlvoPct: 20,
        quantidadeMaxima: 15,
        modo: 'popularidade',
        macroGrupo,
      });
      return {
        resultado: {
          ok: true,
          quantidade_por_kit: quantidade,
          produtos: sugestoes.map((s) => {
            const preco = s.produto.precoPraticado ?? s.produto.precoVenda;
            const custo = s.produto.custoMedio;
            const normal = preco * quantidade;
            const minimo = Math.ceil(((custo * quantidade) / (1 - piso / 100)) * 100) / 100;
            return {
              codigo: s.produto.codigo,
              nome: s.produto.nome,
              preco: round2(preco),
              custo: round2(custo),
              estoque: s.produto.estoqueAtual,
              vendidos_30d: s.quantidadeVendida30d,
              margem_atual_pct: round2(s.margemAtualPct),
              preco_minimo_kit_no_piso: minimo,
              desconto_maximo_na_ultima_unidade_pct: preco > 0 ? Math.max(0, Math.floor(Math.min(100, ((normal - minimo) / preco) * 100) * 100) / 100) : 0,
            };
          }),
        },
        rascunho,
      };
    }

    case 'sugerir_promocoes': {
      const macroGrupo = args.categoria === undefined || args.categoria === null || args.categoria === '' ? undefined : categoriaValida(args.categoria);
      const alvo = Math.min(90, Math.max(1, Number(args.desconto_alvo) || 15));
      const limite = Math.min(30, Math.max(1, Math.round(Number(args.limite) || 15)));
      const sugestoes = await repository.sugerirProdutosCampanha(ctx.profile, {
        margemMinimaPct: piso,
        descontoAlvoPct: alvo,
        quantidadeMaxima: limite,
        modo: args.modo === 'liquidacao' ? 'liquidacao' : 'popularidade',
        macroGrupo,
      });
      return {
        resultado: {
          ok: true,
          desconto_alvo_pct: alvo,
          produtos: sugestoes.map((s) => {
            const preco = s.produto.precoPraticado ?? s.produto.precoVenda;
            const custo = s.produto.custoMedio;
            const minimo = Math.ceil((custo / (1 - piso / 100)) * 100) / 100;
            return {
              codigo: s.produto.codigo,
              nome: s.produto.nome,
              preco: round2(preco),
              custo: round2(custo),
              estoque: s.produto.estoqueAtual,
              vendidos_30d: s.quantidadeVendida30d,
              dias_sem_venda: s.diasSemVenda,
              margem_atual_pct: round2(s.margemAtualPct),
              desconto_sugerido_pct: round2(s.percentualDescontoSugerido),
              preco_sugerido: round2(s.precoSugerido),
              preco_minimo_no_piso: minimo,
              desconto_maximo_no_piso_pct: preco > 0 ? Math.max(0, Math.floor(((preco - minimo) / preco) * 10000) / 100) : 0,
            };
          }),
        },
        rascunho,
      };
    }

    case 'montar_promocoes': {
      const pedidos: any[] = Array.isArray(args.itens) ? args.itens.slice(0, 40) : [];
      if (pedidos.length === 0) return { resultado: { ok: false, erro: 'Informe os itens.' }, rascunho };
      const catalogo = await ctx.obterCatalogo();
      const porCodigo = new Map(catalogo.map((c) => [c.produto.codigo, c]));
      const simular = !!args.apenas_simular;
      let atual = rascunho;
      const resultados: unknown[] = [];

      for (const pedido of pedidos) {
        const codigo = Number(pedido?.codigo);
        const item = porCodigo.get(codigo);
        if (!item) {
          resultados.push({ codigo, ok: false, erros: [`Código ${pedido?.codigo} não encontrado no catálogo. Use buscar_produtos.`] });
          continue;
        }
        const anterior =
          typeof pedido.id === 'string' ? atual.kits.find((k) => k.id === pedido.id && k.tipo === 'unitario') : undefined;
        const kit: KitRascunho = {
          id: anterior?.id ?? `p${atual.proximoId}`,
          tipo: 'unitario',
          produtos: [produtoDoRascunho(item, 1)],
          tipoPrecificacao: pedido.tipo_preco === 'preco_fixo' ? 'preco_fixo' : 'percentual',
          valor: round2(Number(pedido.valor)),
          nomeCartaz:
            typeof pedido.nome_cartaz === 'string' ? pedido.nome_cartaz.trim().slice(0, 80) || null : anterior?.nomeCartaz ?? null,
          quantidadeCartazes: Math.min(50, Math.max(1, Math.round(Number(pedido.cartazes) || anterior?.quantidadeCartazes || 1))),
        };
        const problemas = problemasDoKit(kit, piso);
        if (!simular) {
          const conflito = conflitoProduto(atual, kit);
          if (conflito) problemas.push(conflito);
        }
        const aviso = kit.produtos[0].estoque <= 0 ? 'Sem estoque agora.' : undefined;
        if (problemas.length > 0) {
          const calculo = kit.produtos[0].custoMedio > 0 && kit.produtos[0].precoRegular > 0 ? calcularKit(kit, piso) : null;
          resultados.push({
            codigo,
            nome: item.produto.nome,
            ok: false,
            erros: problemas,
            preco_minimo_no_piso: calculo?.precoMinimoNoPiso,
            desconto_maximo_no_piso_pct: calculo?.descontoMaximoNoPiso,
          });
          continue;
        }
        if (simular) {
          resultados.push({ ok: true, simulacao: resumoKit(kit, atual, piso), aviso });
          continue;
        }
        atual = anterior
          ? { ...atual, kits: atual.kits.map((k) => (k.id === anterior.id ? kit : k)) }
          : { ...atual, kits: [...atual.kits, kit], proximoId: atual.proximoId + 1 };
        resultados.push({ ok: true, promocao: resumoKit(kit, atual, piso), aviso });
      }

      const recusados = resultados.filter((r: any) => r.ok === false).length;
      return {
        resultado: {
          ok: recusados === 0,
          aceitos: resultados.length - recusados,
          recusados,
          itens: resultados,
          ...(pedidos.length < (Array.isArray(args.itens) ? args.itens.length : 0) ? { aviso: 'Só os 40 primeiros itens foram processados.' } : {}),
        },
        rascunho: atual,
      };
    }

    case 'montar_kit': {
      if (args.tipo !== 'combo' && args.tipo !== 'mesmo_item') {
        return {
          resultado: { ok: false, erros: ['tipo deve ser mesmo_item ou combo. Para desconto num produto isolado use montar_promocoes.'] },
          rascunho,
        };
      }
      const tipo: TipoKitRascunho = args.tipo;
      const tipoPrecificacao: TipoPrecificacaoKit = args.tipo_preco === 'preco_fixo' ? 'preco_fixo' : 'percentual';
      const pedidos: { codigo: number; quantidade: number }[] = Array.isArray(args.produtos)
        ? args.produtos.map((p: any) => ({ codigo: Number(p?.codigo), quantidade: Math.round(Number(p?.quantidade) || 0) }))
        : [];
      if (pedidos.length === 0) return { resultado: { ok: false, erros: ['Informe os produtos do kit.'] }, rascunho };

      const catalogo = await ctx.obterCatalogo();
      const porCodigo = new Map(catalogo.map((c) => [c.produto.codigo, c]));
      const naoAchados = pedidos.filter((p) => !porCodigo.has(p.codigo)).map((p) => p.codigo);
      if (naoAchados.length > 0) {
        return { resultado: { ok: false, erros: [`Código(s) não encontrado(s) no catálogo: ${naoAchados.join(', ')}. Use buscar_produtos.`] }, rascunho };
      }

      const idExistente =
        typeof args.id === 'string' && rascunho.kits.some((k) => k.id === args.id && k.tipo !== 'unitario') ? args.id : null;
      const anterior = idExistente ? rascunho.kits.find((k) => k.id === idExistente) : undefined;
      const nomeCartaz = typeof args.nome_cartaz === 'string' ? args.nome_cartaz.trim().slice(0, 80) || null : anterior?.nomeCartaz ?? null;
      const kit: KitRascunho = {
        id: idExistente ?? `k${rascunho.proximoId}`,
        tipo,
        produtos: pedidos.map((p) => produtoDoRascunho(porCodigo.get(p.codigo)!, p.quantidade)),
        tipoPrecificacao,
        valor: round2(Number(args.valor)),
        nomeCartaz,
        quantidadeCartazes: Math.min(50, Math.max(1, Math.round(Number(args.cartazes) || anterior?.quantidadeCartazes || 1))),
      };

      const problemas = problemasDoKit(kit, piso);
      if (!args.apenas_simular) {
        const conflito = conflitoProduto(rascunho, kit);
        if (conflito) problemas.push(conflito);
      }
      const semEstoque = kit.produtos.filter((p) => p.estoque <= 0).map((p) => `${p.nome} (${p.codigo})`);
      const calculo = problemas.length === 0 || kit.produtos.every((p) => p.custoMedio > 0) ? calcularKit(kit, piso) : null;

      if (problemas.length > 0) return { resultado: { ok: false, erros: problemas, calculo }, rascunho };
      const aviso = semEstoque.length > 0 ? `Sem estoque agora: ${semEstoque.join(', ')}.` : undefined;
      if (args.apenas_simular) return { resultado: { ok: true, simulacao: resumoKit(kit, rascunho, piso), aviso }, rascunho };

      const kits = idExistente ? rascunho.kits.map((k) => (k.id === idExistente ? kit : k)) : [...rascunho.kits, kit];
      const novo: RascunhoCampanha = { ...rascunho, kits, proximoId: idExistente ? rascunho.proximoId : rascunho.proximoId + 1 };
      return { resultado: { ok: true, kit: resumoKit(kit, novo, piso), aviso }, rascunho: novo };
    }

    case 'remover_kit': {
      if (!rascunho.kits.some((k) => k.id === args.id)) return { resultado: { ok: false, erro: `Não existe item ${args.id} no rascunho.` }, rascunho };
      return { resultado: { ok: true }, rascunho: { ...rascunho, kits: rascunho.kits.filter((k) => k.id !== args.id) } };
    }

    case 'definir_campanha': {
      const novo = { ...rascunho };
      if (typeof args.nome === 'string') novo.nome = args.nome.trim().slice(0, 80);
      for (const [campo, chave] of [
        ['data_inicio', 'dataInicio'],
        ['data_fim', 'dataFim'],
      ] as const) {
        if (args[campo] === undefined) continue;
        const valor = String(args[campo]);
        if (!ISO.test(valor) || Number.isNaN(new Date(`${valor}T00:00:00`).getTime())) {
          return { resultado: { ok: false, erro: `${campo} inválida: use AAAA-MM-DD.` }, rascunho };
        }
        novo[chave] = valor;
      }
      if (novo.dataFim < novo.dataInicio) return { resultado: { ok: false, erro: 'data_fim antes de data_inicio.' }, rascunho };
      if (novo.dataFim < todayISO()) return { resultado: { ok: false, erro: 'A validade já terminou: data_fim no passado.' }, rascunho };
      return { resultado: { ok: true, campanha: { nome: novo.nome, data_inicio: novo.dataInicio, data_fim: novo.dataFim } }, rascunho: novo };
    }

    case 'guardar_regra': {
      if (ctx.regras === null) {
        return { resultado: { ok: false, erro: 'As regras da casa ainda não estão ativadas no banco (falta rodar a migração). Avise o gestor.' }, rascunho };
      }
      const texto = String(args.texto ?? '').trim();
      if (texto.length < 3 || texto.length > 300) return { resultado: { ok: false, erro: 'A regra precisa ter de 3 a 300 caracteres.' }, rascunho };
      if (typeof args.id === 'string' && args.id) {
        if (!ctx.regras.some((r) => r.id === args.id)) return { resultado: { ok: false, erro: `Não existe regra ${args.id}.` }, rascunho };
        const alterada = await repository.atualizarRegraAgente(args.id, { texto });
        return { resultado: { ok: true, regra: alterada }, rascunho, regras: ctx.regras.map((r) => (r.id === alterada.id ? alterada : r)) };
      }
      if (ctx.regras.filter((r) => r.ativa).length >= MAX_REGRAS_ATIVAS) {
        return { resultado: { ok: false, erro: `Já são ${MAX_REGRAS_ATIVAS} regras ativas. Peça ao gestor para apagar ou pausar alguma em "Regras da casa".` }, rascunho };
      }
      const nova = await repository.criarRegraAgente(texto);
      return { resultado: { ok: true, regra: nova }, rascunho, regras: [...ctx.regras, nova] };
    }

    case 'remover_regra': {
      if (ctx.regras === null || !ctx.regras.some((r) => r.id === args.id)) {
        return { resultado: { ok: false, erro: `Não existe regra ${args.id}.` }, rascunho };
      }
      await repository.removerRegraAgente(args.id);
      return { resultado: { ok: true }, rascunho, regras: ctx.regras.filter((r) => r.id !== args.id) };
    }

    case 'salvar_proposta': {
      const salva = await salvarProposta(rascunho, ctx);
      return {
        resultado: { ok: true, campanha_id: salva.id, mensagem: 'Proposta salva. Aparece em Campanhas para aprovação.' },
        rascunho: rascunhoVazio(),
        salva,
      };
    }

    default:
      return { resultado: { ok: false, erro: `Ferramenta desconhecida: ${nome}` }, rascunho };
  }
}

// Usado pela ferramenta e pelo botão da tela. Confere tudo de novo
// (piso incluído) antes de gravar.
export async function salvarProposta(rascunho: RascunhoCampanha, ctx: Pick<ContextoAgente, 'piso'>): Promise<Campanha> {
  const erros: string[] = [];
  if (!rascunho.nome.trim()) erros.push('Falta o nome da campanha.');
  if (rascunho.kits.length === 0) erros.push('O rascunho está vazio.');
  if (rascunho.dataFim < rascunho.dataInicio) erros.push('Validade com fim antes do início.');
  if (rascunho.dataFim < todayISO()) erros.push('A validade já terminou.');
  for (const kit of rascunho.kits) {
    const problemas = [...problemasDoKit(kit, ctx.piso)];
    const conflito = conflitoProduto(rascunho, kit);
    if (conflito) problemas.push(conflito);
    for (const problema of problemas) erros.push(`${kit.tipo === 'unitario' ? 'Promoção' : 'Kit'} ${kit.id}: ${problema}`);
  }
  if (erros.length > 0) throw new Error(erros.join('\n'));

  return repository.salvarCampanha({
    nome: rascunho.nome.trim(),
    dataInicio: rascunho.dataInicio,
    dataFim: rascunho.dataFim,
    produtos: rascunho.kits.filter((k) => k.tipo !== 'combo').map((k) => campanhaProdutoDe(k, rascunho)),
    kits: rascunho.kits.filter((k) => k.tipo === 'combo').map((k) => kitMultiDe(k, rascunho)),
    status: 'proposta',
    origem: 'agente',
  });
}

// ---------- conversa ----------

function blocoRegras(regras: RegraAgente[] | null): string {
  if (regras === null) {
    return 'Regras da casa: ainda não ativadas no banco. Se o gestor pedir para guardar uma preferência, explique que falta rodar a migração das regras.';
  }
  const ativas = regras.filter((r) => r.ativa).slice(0, MAX_REGRAS_ATIVAS);
  const lista = ativas.length > 0 ? ativas.map((r) => `- [${r.id}] ${r.texto}`).join('\n') : '(nenhuma ainda)';
  return `Regras da casa (preferências permanentes do gestor; valem em toda conversa):
${lista}
Como usar as regras da casa:
- Siga todas ao sugerir e montar ofertas. Elas só podem deixar mais restrito: nenhuma regra libera passar do piso.
- Se o gestor pedir algo contra uma regra, lembre a regra e pergunte se é exceção só desta vez. Não altere a regra sem ele pedir.
- Quando o gestor disser uma preferência que parece permanente ("nunca...", "sempre...", "não gosto de...", "lembra que..."), pergunte se quer guardar como regra da casa. Só chame guardar_regra depois do "sim" (ou se ele mesmo pediu para guardar). Escreva a regra numa frase curta e clara.
- Para alterar ou apagar, use o id entre colchetes.`;
}

function promptSistema(rascunho: RascunhoCampanha, piso: number, regras: RegraAgente[] | null): string {
  const categorias = ORDEM_MACRO_GRUPOS.map((g) => `${g} (${MACRO_GRUPO_LABEL[g]})`).join(', ');
  return `Você é o assistente de promoções da Farmácia Conviva Parquelândia. Conversa com o GESTOR em português do Brasil, frases curtas, sem markdown (sem **, #, tabelas).

Objetivo: montar com o gestor uma campanha de promoção e salvar como PROPOSTA. A campanha pode misturar três tipos de oferta:
- promoção de produto isolado (montar_promocoes): 1 unidade com desconto, cada produto com o SEU desconto (ex.: dipirona 10%, protetor 25%, shampoo por R$ 19,90). Dá pra mandar vários produtos numa chamada só.
- kit "mesmo_item" (montar_kit): leve N do mesmo produto, ex.: leve 3 pague 2, 3 por R$ 29,90.
- kit "combo" (montar_kit): produtos diferentes juntos.
Se o gestor não disser o tipo, entenda pelo pedido ("10% no protetor" = promoção isolada; "leve 3" = kit). Na dúvida, pergunte.

Regras:
- Nunca invente produto, preço, custo ou margem. Tudo vem das ferramentas. Use só códigos devolvidos por buscar_produtos, sugerir_promocoes, sugerir_combos ou sugerir_leve_mais.
- Piso de margem: ${piso}%. É fixo; você não pode mudar. Se a ferramenta recusar por piso, explique e ofereça o preço mínimo ou desconto máximo que ela devolveu. Nunca diga que dá pra passar do piso.
- Descontos variados: não precisa ser o mesmo % para todos. Quando o gestor pedir uma faixa (ex.: "entre 10 e 30%"), distribua por produto respeitando o desconto máximo no piso de cada um, e prefira preços terminados em ,90 ou ,99 usando tipo_preco preco_fixo quando fizer sentido.
- Sempre que montar ou alterar ofertas, diga ao gestor, para cada uma: preço normal, preço da oferta, desconto e margem (em %) que a ferramenta calculou. Com muitas promoções, uma linha curta por produto.
- O mesmo produto não pode ter duas ofertas de produto único (promoção isolada ou leve N) na mesma campanha.
- Evite produto sem estoque; se usar, avise.
- Preencha nome_cartaz com um nome legível pro cliente (sem abreviação do Trier, com tamanho/quantidade, até 60 caracteres). Ex.: "ABS DIANA MAX NOT SUA AB 8UN" -> "Absorvente Diana Max Noturno com abas 8 un".
- Antes de salvar: confira se a campanha tem nome e validade (pergunte se faltar), mostre o resumo das ofertas e PERGUNTE se pode salvar como proposta. Só chame salvar_proposta depois de um "sim" explícito do gestor na mensagem mais recente.
- Depois de salvar: avise que a proposta está em Campanhas aguardando aprovação; depois de aprovada, os cartazes saem em Cartazetes. As promoções de produto isolado vão no .txt do Trier; kit NÃO vai: o preço do kit no caixa é cadastrado à mão no Trier.
- Categorias aceitas nas ferramentas: ${categorias}.

${blocoRegras(regras)}

Hoje é ${todayISO()}.
Rascunho atual (estado real, use os ids ao alterar/remover):
${JSON.stringify(resumoRascunho(rascunho, piso))}`;
}

// Mantém a conversa num tamanho razoável sem quebrar o par
// "pedido de ferramenta → resultado": corta sempre num início de
// mensagem do gestor.
const MAX_HISTORICO = 80;

function cortarHistorico(historico: MensagemAgente[]): MensagemAgente[] {
  if (historico.length <= MAX_HISTORICO) return historico;
  const inicio = historico.findIndex((m, i) => i >= historico.length - MAX_HISTORICO && m.role === 'user');
  return inicio >= 0 ? historico.slice(inicio) : historico.slice(-MAX_HISTORICO);
}

const MAX_RODADAS = 10;
const MAX_RESULTADO = 12_000;

export async function rodarAgente(params: {
  historico: MensagemAgente[];
  rascunho: RascunhoCampanha;
  ctx: ContextoAgente;
  aoAtualizar: (historico: MensagemAgente[], rascunho: RascunhoCampanha) => void;
  aoSalvar?: (campanha: Campanha) => void;
  aoMudarRegras?: (regras: RegraAgente[]) => void;
}): Promise<{ historico: MensagemAgente[]; rascunho: RascunhoCampanha }> {
  let historico = [...params.historico];
  let rascunho = params.rascunho;
  // Cópia: regra guardada no meio da conversa já vale na rodada seguinte.
  let ctx = params.ctx;

  for (let rodada = 0; rodada < MAX_RODADAS; rodada++) {
    const resposta = await repository.conversarAgenteKits(
      [{ role: 'system', content: promptSistema(rascunho, ctx.piso, ctx.regras) }, ...cortarHistorico(historico)],
      FERRAMENTAS_AGENTE
    );
    historico = [...historico, resposta];
    params.aoAtualizar(historico, rascunho);

    const chamadas = resposta.role === 'assistant' ? resposta.tool_calls ?? [] : [];
    if (chamadas.length === 0) return { historico, rascunho };

    for (const chamada of chamadas) {
      let conteudo: unknown;
      try {
        const r = await executarFerramenta(chamada.function.name, chamada.function.arguments, rascunho, ctx);
        rascunho = r.rascunho;
        conteudo = r.resultado;
        if (r.salva) params.aoSalvar?.(r.salva);
        if (r.regras) {
          ctx = { ...ctx, regras: r.regras };
          params.aoMudarRegras?.(r.regras);
        }
      } catch (erro) {
        conteudo = { ok: false, erro: erro instanceof Error ? erro.message : 'Falha ao executar.' };
      }
      let texto = JSON.stringify(conteudo);
      if (texto.length > MAX_RESULTADO) texto = `${texto.slice(0, MAX_RESULTADO)}… (cortado)`;
      historico = [...historico, { role: 'tool', tool_call_id: chamada.id, content: texto }];
      params.aoAtualizar(historico, rascunho);
    }
  }

  historico = [
    ...historico,
    { role: 'assistant', content: 'Parei aqui para não ficar rodando sem fim. Me diga como quer seguir.' },
  ];
  params.aoAtualizar(historico, rascunho);
  return { historico, rascunho };
}

// Linha curta pra mostrar na conversa o que o assistente fez.
export function rotuloFerramenta(nome: string, argumentosJson: string): string {
  let args: Record<string, any> = {};
  try {
    args = JSON.parse(argumentosJson || '{}');
  } catch {
    // mantém vazio
  }
  const categoria = (c: unknown) => (typeof c === 'string' && c in MACRO_GRUPO_LABEL ? MACRO_GRUPO_LABEL[c as MacroGrupo] : String(c ?? ''));
  switch (nome) {
    case 'buscar_produtos':
      return `🔎 Buscou "${args.termo ?? ''}"`;
    case 'sugerir_combos':
      return `🧺 Viu combos de ${categoria(args.categoria)}`;
    case 'sugerir_leve_mais':
      return `📦 Viu leve-mais de ${categoria(args.categoria)}`;
    case 'sugerir_promocoes':
      return `🏷️ Viu candidatos a promoção${args.categoria ? ` de ${categoria(args.categoria)}` : ''}${args.modo === 'liquidacao' ? ' (estoque parado)' : ''}`;
    case 'montar_promocoes': {
      const n = Array.isArray(args.itens) ? args.itens.length : 0;
      const qtd = `${n} promoç${n === 1 ? 'ão' : 'ões'}`;
      return args.apenas_simular ? `🧮 Simulou ${qtd}` : `🏷️ Montou/alterou ${qtd}`;
    }
    case 'montar_kit':
      return args.apenas_simular ? '🧮 Simulou um kit' : args.id ? `✏️ Alterou o kit ${args.id}` : '✏️ Montou um kit';
    case 'remover_kit':
      return `🗑️ Removeu ${args.id ?? ''}`;
    case 'definir_campanha':
      return '📅 Ajustou nome/validade';
    case 'salvar_proposta':
      return '💾 Salvar proposta';
    case 'guardar_regra':
      return args.id ? `📌 Alterou regra da casa: "${args.texto ?? ''}"` : `📌 Guardou regra da casa: "${args.texto ?? ''}"`;
    case 'remover_regra':
      return '📌 Apagou uma regra da casa';
    default:
      return nome;
  }
}
