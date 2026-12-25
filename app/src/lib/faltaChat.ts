// "Não temos" no campo de digitação do chat: reconhece a frase e monta o
// texto da alternativa (supabase/migracao_chat_alternativas_falta.sql).
// Medição de 30/11 a 20/12: sem alternativa, 19% das conversas fecharam;
// com alternativa, 43%.
import { AlternativasFalta, ProdutoAlternativa } from '../types/domain';
import { formatBRL } from './format';

const SEM_ACENTO = /[\u0300-\u036f]/g;

// As mesmas frases da medição (supabase/diagnostico_nao_temos.sql).
const FALTA =
  /\bnao (temos|tem|tenho|trabalhamos|vamos ter|estamos com|estou com)\b|\bacabou\b|\bem falta\b|\besgot|\bzerad|\bsem estoque\b|\bfaltando\b/;
// "não tem taxa", "não tem problema", "acabou de sair"... não é produto:
// sai do texto antes de procurar a falta. Entrega e encarte entraram em
// 23/12/2026: "não tem entrega pra sair" foi gravado como falta da TAXA DE
// ENTREGA, e "não temos encarte" acionava o aviso.
const NAO_E_FALTA =
  /\bnao tem (taxa|problema|como|risco|desconto|de que|porque|por que)\b|\bnao (temos|tem|tenho) (entregas?|entregador\w*|motoboy\w*|motoqueiro\w*|moto|troco|maquin\w*|receitas?|encartes?|panfletos?|folhetos?|catalogo)\b|\btaxa de entrega\b|\bacabou de\b/g;

function normalizar(texto: string): string {
  return texto.normalize('NFD').replace(SEM_ACENTO, '').toLowerCase().replace(/\s+/g, ' ');
}

export function pareceFalta(texto: string): boolean {
  return FALTA.test(normalizar(texto).replace(NAO_E_FALTA, ' '));
}

// Pode oferecer direto (botão "Usar"): tudo, menos a troca restrita
// (faixa terapêutica estreita). Decisão do usuário (25/12/2026): remédio
// com receita e outra dose ou forma também ganham "Usar"; quem confere a
// receita é o balconista, não a farmacêutica.
export function podeOferecer(p: ProdutoAlternativa, _lista: 'equivalentes' | 'mesmoPrincipio' | 'parecidos'): boolean {
  return !p.restrita;
}

// Sem certeza do produto não há opção a mostrar: a lista seria de outro
// produto ("tala para dedo martelo" virava oxímetro).
export function temOpcao(a: AlternativasFalta | null): boolean {
  if (!a || !a.certeza) return false;
  return (
    a.comNome.length > 0 ||
    a.equivalentes.length > 0 ||
    a.parecidos.length > 0 ||
    a.mesmoPrincipio.length > 0
  );
}

// O que vai para chat_avisos_falta: termo, certeza e os códigos que cada
// lista mostrou (os nomes saem do catálogo na hora de analisar).
export function resumoAviso(a: AlternativasFalta | null): Record<string, unknown> | null {
  if (!a) return null;
  const codigos = (l: ProdutoAlternativa[]) => l.map((p) => p.codigo);
  return {
    fonte: a.fonte,
    termo: a.termo,
    achou: a.achou,
    certeza: a.certeza,
    com_nome: codigos(a.comNome),
    equivalentes: codigos(a.equivalentes),
    outra_caixa: codigos(a.mesmoPrincipio.filter((p) => p.soEmbalagem)),
    outra_dose: codigos(a.mesmoPrincipio.filter((p) => !p.soEmbalagem)),
    parecidos: codigos(a.parecidos),
  };
}

// "INDAPAMIDA 1,5MG 30CP REV L.P" -> "Indapamida 1,5mg 30cp Rev L.p":
// o vendedor ainda pode ajustar antes de enviar.
// tamanho de fralda/roupa íntima fica em maiúscula: "G/XG", "EG", "AD"
const TAMANHO = /^(RN|P|M|G|XG|XXG|XXXG|EG|PM|AD)$|^[A-Z]{1,3}\/[A-Z]{1,3}$/;

export function nomeLegivel(nome: string): string {
  return nome
    .trim()
    .split(/\s+/)
    .map((w) =>
      TAMANHO.test(w) ? w : /\d/.test(w) ? w.toLowerCase() : w.charAt(0) + w.slice(1).toLowerCase(),
    )
    .join(' ');
}

// Etiqueta do tipo no aviso (pelo grupo do Trier)
export const ROTULO_TIPO: Record<'generico' | 'similar' | 'marca', string> = {
  generico: 'Genérico',
  similar: 'Similar',
  marca: 'Marca',
};

// "PRATI DONADUZZI" -> "Prati Donaduzzi"
export function laboratorioLegivel(lab: string | null): string | null {
  if (!lab) return null;
  return lab
    .trim()
    .toLowerCase()
    .replace(/(^|[\s/-])(\p{L})/gu, (_, sep: string, letra: string) => sep + letra.toUpperCase());
}

// Frase que entra no fim do que o vendedor escreveu: preço com a pergunta
// de fechamento junto (o guia de fechamento: preço solto fecha menos).
// Genérico e similar vão ditos: o cliente pergunta "tem genérico?".
export function fraseAlternativa(p: ProdutoAlternativa, lista: 'equivalentes' | 'mesmoPrincipio' | 'parecidos'): string {
  const nome = nomeLegivel(p.nome);
  const preco = p.preco != null && p.preco > 0 ? ` por ${formatBRL(p.preco)}` : '';
  const tipo = p.tipo === 'generico' ? 'o genérico ' : p.tipo === 'similar' ? 'o similar ' : '';
  // outra dose ou forma vai dita: o cliente precisa ver que não é igual
  const igual =
    lista === 'equivalentes'
      ? ', mesmo remédio e mesma dose,'
      : lista === 'mesmoPrincipio'
        ? p.soEmbalagem
          ? ', mesmo remédio em outra caixa,'
          : ', mesmo remédio em outra dose ou apresentação,'
        : '';
  return `Mas temos ${tipo}${nome}${igual}${preco}. Posso mandar entregar?`;
}

export function juntarFrase(texto: string, frase: string): string {
  const base = texto.replace(/\s+$/, '');
  if (!base) return frase;
  return /[.!?]$/.test(base) ? `${base} ${frase}` : `${base}. ${frase}`;
}
