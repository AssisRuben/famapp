import { RespostaRapida } from '../types/domain';

// Quantas aparecem na lista do "/".
export const MAX_SUGESTOES = 8;

const semAcento = (s: string) => s.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();

// Mesma regra do banco (chat_salvar_resposta): sem "/", minúsculo, sem acento.
export function normalizarAtalho(texto: string): string {
  return semAcento(texto)
    .replace(/^\/+/, '')
    .replace(/[^a-z0-9_-]/g, '')
    .slice(0, 30);
}

// "/" no começo do campo ou depois de espaço, até o cursor. "1/2" e
// "https://" não contam.
export function comandoNoCursor(texto: string, cursor: number): { inicio: number; fim: number; termo: string } | null {
  const antes = texto.slice(0, cursor);
  const m = /(^|\s)\/([^\s/]*)$/.exec(antes);
  if (!m) return null;
  return { inicio: m.index + m[1].length, fim: cursor, termo: semAcento(m[2]) };
}

// Atalho igual primeiro, depois atalho que começa com o termo, atalho que
// contém, e por último o texto que contém. Pessoal antes da loja.
export function filtrarRespostas(respostas: RespostaRapida[], termo: string): RespostaRapida[] {
  const nota = (r: RespostaRapida) => {
    if (!termo) return 0;
    if (r.atalho === termo) return 0;
    if (r.atalho.startsWith(termo)) return 1;
    if (r.atalho.includes(termo)) return 2;
    if (semAcento(r.texto).includes(termo)) return 3;
    return -1;
  };
  return respostas
    .map((r) => ({ r, n: nota(r) }))
    .filter((x) => x.n >= 0)
    .sort((a, b) => a.n - b.n || Number(a.r.daLoja) - Number(b.r.daLoja) || a.r.atalho.localeCompare(b.r.atalho))
    .slice(0, MAX_SUGESTOES)
    .map((x) => x.r);
}

// "MARIA DA SILVA" -> "Maria". Nome do WhatsApp sem letra (emoji,
// número) não serve.
export function primeiroNome(nome: string | null | undefined): string | null {
  const palavra = (nome ?? '').trim().split(/\s+/)[0] ?? '';
  const letras = palavra.replace(/[^A-Za-zÀ-ÿ'-]/g, '');
  if (letras.length < 2) return null;
  return letras.charAt(0).toUpperCase() + letras.slice(1).toLowerCase();
}

// Troca {cliente} e {vendedor}. Sem o nome, tira junto a vírgula/espaço
// de antes: "Bom dia, {cliente}!" -> "Bom dia!".
export function preencherResposta(texto: string, nomes: { cliente: string | null; vendedor: string | null }): string {
  const trocar = (s: string, chave: string, valor: string | null) =>
    valor ? s.replace(new RegExp(`\\{${chave}\\}`, 'gi'), valor) : s.replace(new RegExp(`,?[ \\t]*\\{${chave}\\}`, 'gi'), '');
  return trocar(trocar(texto, 'cliente', nomes.cliente), 'vendedor', nomes.vendedor)
    .replace(/^[ \t,]+/, '')
    .replace(/[ \t]{2,}/g, ' ');
}

// Põe a resposta no lugar do "/termo"; o resto do texto fica.
export function inserirResposta(texto: string, comando: { inicio: number; fim: number }, resposta: string): string {
  const depois = texto.slice(comando.fim);
  const separador = depois && !/^\s/.test(depois) ? ' ' : '';
  return texto.slice(0, comando.inicio) + resposta + separador + depois;
}
