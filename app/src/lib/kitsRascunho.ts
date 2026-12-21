// Rascunho de kits do assistente (21/12/2026) e as contas dele: preço,
// margem e piso. Sem acesso a banco, de propósito — é a parte que decide
// se um kit pode entrar, então fica isolada e testável.
import { CampanhaProduto, KitMultiProduto, KitPromocao, TipoPrecificacaoKit } from '../types/domain';
import { formatBRL, todayISO } from './format';
import {
  descricaoKit,
  descricaoKitMultiProduto,
  margemResultanteKitMultiProduto,
  margemResultanteKitProdutoUnico,
  resumoUnitarioDoKit,
} from './kits';

export interface ProdutoKitRascunho {
  codigo: number;
  nome: string;
  codigoBarras: string;
  quantidade: number;
  precoRegular: number;
  custoMedio: number;
  estoque: number;
}

export type TipoKitRascunho = 'mesmo_item' | 'combo';

export interface KitRascunho {
  id: string;
  tipo: TipoKitRascunho;
  produtos: ProdutoKitRascunho[];
  tipoPrecificacao: TipoPrecificacaoKit;
  // % (percentual) ou R$ do kit inteiro (preco_fixo).
  valor: number;
  nomeCartaz: string | null;
  quantidadeCartazes: number;
}

export interface RascunhoCampanha {
  nome: string;
  dataInicio: string;
  dataFim: string;
  kits: KitRascunho[];
  proximoId: number;
}

function somarDias(iso: string, dias: number): string {
  const data = new Date(`${iso}T00:00:00`);
  data.setDate(data.getDate() + dias);
  return `${data.getFullYear()}-${String(data.getMonth() + 1).padStart(2, '0')}-${String(data.getDate()).padStart(2, '0')}`;
}

export function rascunhoVazio(): RascunhoCampanha {
  const hoje = todayISO();
  return { nome: '', dataInicio: hoje, dataFim: somarDias(hoje, 7), kits: [], proximoId: 1 };
}

export function round2(valor: number): number {
  return Math.round(valor * 100) / 100;
}

// ---------- conversão pro formato do resto do app ----------

export function kitPromocaoDe(kit: KitRascunho): KitPromocao {
  return {
    quantidadeMinima: kit.produtos[0]?.quantidade ?? 2,
    tipoPrecificacao: kit.tipoPrecificacao,
    percentualDescontoItem: kit.tipoPrecificacao === 'percentual' ? kit.valor : null,
    precoFixo: kit.tipoPrecificacao === 'preco_fixo' ? kit.valor : null,
  };
}

export function kitMultiDe(kit: KitRascunho, rascunho: RascunhoCampanha): KitMultiProduto {
  return {
    id: kit.id,
    nome: kit.nomeCartaz,
    tipoPrecificacao: kit.tipoPrecificacao,
    percentualDescontoItem: kit.tipoPrecificacao === 'percentual' ? kit.valor : null,
    precoFixo: kit.tipoPrecificacao === 'preco_fixo' ? kit.valor : null,
    quantidadeCartazes: kit.quantidadeCartazes,
    dataInicio: rascunho.dataInicio,
    dataFim: rascunho.dataFim,
    produtos: kit.produtos.map((p) => ({
      codigoProduto: p.codigo,
      nomeProduto: p.nome,
      quantidade: p.quantidade,
      precoRegular: p.precoRegular,
      custoMedio: p.custoMedio,
    })),
  };
}

export function campanhaProdutoDe(kit: KitRascunho, rascunho: RascunhoCampanha): CampanhaProduto {
  const p = kit.produtos[0];
  const kitPromocao = kitPromocaoDe(kit);
  return {
    codigoProduto: p.codigo,
    codigoBarras: p.codigoBarras,
    nomeProduto: p.nome,
    precoRegular: p.precoRegular,
    custoMedio: p.custoMedio,
    ...resumoUnitarioDoKit(kitPromocao, p.precoRegular, p.custoMedio),
    quantidadeCartazes: kit.quantidadeCartazes,
    dataInicio: rascunho.dataInicio,
    dataFim: rascunho.dataFim,
    tipoPromocao: 'kit',
    kit: kitPromocao,
    // undefined = não mexe no nome já gravado do produto quando o
    // assistente não sugeriu nenhum (null apagaria).
    nomeCartaz: kit.nomeCartaz ?? undefined,
  };
}

export function descricaoKitRascunho(kit: KitRascunho, rascunho: RascunhoCampanha): string {
  return kit.tipo === 'mesmo_item' ? descricaoKit(kitPromocaoDe(kit)) : descricaoKitMultiProduto(kitMultiDe(kit, rascunho));
}

// ---------- cálculo e piso ----------

export interface CalculoKit {
  precoNormal: number;
  precoKit: number;
  custo: number;
  lucro: number;
  margemPct: number;
  descontoPct: number;
  // Limites pelo piso, pra o assistente saber até onde pode ir.
  precoMinimoNoPiso: number;
  descontoMaximoNoPiso: number;
}

export function calcularKit(kit: KitRascunho, piso: number): CalculoKit {
  const precoNormal = round2(kit.produtos.reduce((acc, p) => acc + p.precoRegular * p.quantidade, 0));
  const custo = round2(kit.produtos.reduce((acc, p) => acc + p.custoMedio * p.quantidade, 0));
  const precoKit =
    kit.tipo === 'mesmo_item'
      ? margemResultanteKitProdutoUnico(kitPromocaoDe(kit), kit.produtos[0].precoRegular, kit.produtos[0].custoMedio).totalPago
      : margemResultanteKitMultiProduto(kitMultiDe(kit, rascunhoVazio())).precoFinal;
  const pisoSeguro = Math.min(95, Math.max(0, piso));
  // Arredonda pra cima: R$ 0,01 abaixo já furaria o piso.
  const precoMinimoNoPiso = Math.ceil((custo / (1 - pisoSeguro / 100)) * 100) / 100;
  // No "mesmo item" percentual o desconto é só na última unidade; no
  // combo, sobre o total.
  const unitario = kit.produtos[0]?.precoRegular ?? 0;
  const folga = precoNormal - precoMinimoNoPiso;
  const descontoMaximoNoPiso =
    kit.tipo === 'mesmo_item' && kit.tipoPrecificacao === 'percentual'
      ? unitario > 0
        ? Math.floor(Math.min(100, (folga / unitario) * 100) * 100) / 100
        : 0
      : precoNormal > 0
        ? Math.floor((folga / precoNormal) * 100 * 100) / 100
        : 0;
  return {
    precoNormal,
    precoKit: round2(precoKit),
    custo,
    lucro: round2(precoKit - custo),
    margemPct: precoKit > 0 ? round2(((precoKit - custo) / precoKit) * 100) : 0,
    descontoPct: precoNormal > 0 ? round2(((precoNormal - precoKit) / precoNormal) * 100) : 0,
    precoMinimoNoPiso,
    descontoMaximoNoPiso: Math.max(0, descontoMaximoNoPiso),
  };
}

// Lista vazia = kit pode entrar.
export function problemasDoKit(kit: KitRascunho, piso: number): string[] {
  const problemas: string[] = [];
  for (const p of kit.produtos) {
    if (!(p.custoMedio > 0)) problemas.push(`${p.nome} (${p.codigo}) está sem custo no cadastro — não dá pra garantir o piso de margem.`);
    if (!(p.precoRegular > 0)) problemas.push(`${p.nome} (${p.codigo}) está sem preço.`);
  }
  if (kit.tipo === 'mesmo_item') {
    if (kit.produtos.length !== 1) problemas.push('Kit "mesmo item" tem exatamente 1 produto.');
    const q = kit.produtos[0]?.quantidade ?? 0;
    if (q < 2 || q > 12) problemas.push('Kit "mesmo item" precisa de 2 a 12 unidades.');
  } else {
    const codigos = new Set(kit.produtos.map((p) => p.codigo));
    if (codigos.size < 2 || codigos.size !== kit.produtos.length) problemas.push('Combo precisa de 2 a 5 produtos diferentes, sem repetir código.');
    if (kit.produtos.length > 5) problemas.push('Combo com no máximo 5 produtos.');
    if (kit.produtos.some((p) => p.quantidade < 1 || p.quantidade > 6)) problemas.push('Quantidade de cada produto do combo: de 1 a 6.');
  }
  if (kit.tipoPrecificacao === 'percentual' && !(kit.valor > 0 && kit.valor <= 100)) problemas.push('Desconto precisa ser entre 0 e 100%.');
  if (kit.tipoPrecificacao === 'preco_fixo' && !(kit.valor > 0)) problemas.push('Preço fixo precisa ser maior que zero.');
  if (problemas.length > 0) return problemas;

  const c = calcularKit(kit, piso);
  if (c.precoKit >= c.precoNormal - 0.005) problemas.push(`Sem desconto: o kit sai ${formatBRL(c.precoKit)}, igual ou acima do preço normal ${formatBRL(c.precoNormal)}.`);
  if (c.precoMinimoNoPiso > c.precoNormal) {
    problemas.push(`Esses produtos já vendem abaixo do piso de ${piso.toLocaleString('pt-BR')}% sem desconto nenhum — não dá pra fazer kit com eles.`);
  } else if (c.precoKit < c.precoMinimoNoPiso - 0.005) {
    problemas.push(
      `Abaixo do piso de margem de ${piso.toLocaleString('pt-BR')}%: margem ${c.margemPct.toLocaleString('pt-BR')}%. ` +
        `Preço mínimo do kit: ${formatBRL(c.precoMinimoNoPiso)}` +
        (kit.tipoPrecificacao === 'percentual' ? `; desconto máximo: ${c.descontoMaximoNoPiso.toLocaleString('pt-BR')}%.` : '.')
    );
  }
  return problemas;
}

