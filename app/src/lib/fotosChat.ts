import { useEffect, useState } from 'react';
import AsyncStorage from '@react-native-async-storage/async-storage';
import { repository } from '../data';

// Foto do WhatsApp dos clientes, "como o Gmail": pede na hora (função
// chat-foto do Supabase), só das conversas que aparecem na tela, e guarda
// no aparelho por 24 h. Nada vai pro banco.

const CHAVE = '@farmapp/chat-fotos';
const VALIDADE_MS = 24 * 3600_000;
// não deu pra consultar (Evolution fora, função não instalada): tenta depois
const ESPERA_ERRO_MS = 10 * 60_000;
const LOTE = 25;
const JUNTAR_MS = 80;

interface Entrada {
  // null = sem foto
  url: string | null;
  ate: number;
  erro?: boolean;
}

const cache = new Map<string, Entrada>();
const ouvintes = new Map<string, Set<() => void>>();
const pendentes = new Set<string>();
const pedindo = new Set<string>();
// já pediu link novo depois de a imagem falhar (link vencido)
const renovadas = new Set<string>();
let doDisco: Promise<void> | null = null;
let timerPedido: ReturnType<typeof setTimeout> | null = null;
let timerDisco: ReturnType<typeof setTimeout> | null = null;

const valida = (id: string) => (cache.get(id)?.ate ?? 0) > Date.now();

function avisar(id: string): void {
  ouvintes.get(id)?.forEach((f) => f());
}

function carregarDisco(): Promise<void> {
  doDisco ??= AsyncStorage.getItem(CHAVE)
    .then((json) => {
      const agora = Date.now();
      const salvas = JSON.parse(json ?? '{}') as Record<string, Entrada>;
      for (const [id, e] of Object.entries(salvas)) {
        if (e.ate > agora && !cache.has(id)) cache.set(id, e);
      }
    })
    .catch(() => {});
  return doDisco;
}

function salvarDisco(): void {
  if (timerDisco) return;
  timerDisco = setTimeout(() => {
    timerDisco = null;
    const agora = Date.now();
    const salvar: Record<string, Entrada> = {};
    cache.forEach((e, id) => {
      if (!e.erro && e.ate > agora) salvar[id] = e;
    });
    AsyncStorage.setItem(CHAVE, JSON.stringify(salvar)).catch(() => {});
  }, 1000);
}

async function buscarPendentes(): Promise<void> {
  timerPedido = null;
  await carregarDisco();
  const ids = [...pendentes];
  pendentes.clear();
  const faltam = ids.filter((id) => !valida(id) && !pedindo.has(id));
  ids.filter(valida).forEach(avisar); // vieram do disco
  for (let i = 0; i < faltam.length; i += LOTE) {
    const lote = faltam.slice(i, i + LOTE);
    lote.forEach((id) => pedindo.add(id));
    let fotos: Record<string, string | null> = {};
    try {
      fotos = await repository.getFotosChat(lote);
    } catch {
      // segue: todas do lote ficam como erro
    }
    const agora = Date.now();
    for (const id of lote) {
      pedindo.delete(id);
      cache.set(
        id,
        id in fotos ? { url: fotos[id], ate: agora + VALIDADE_MS } : { url: null, ate: agora + ESPERA_ERRO_MS, erro: true }
      );
      avisar(id);
    }
    salvarDisco();
  }
}

// Pede de uma vez as que ainda não tem (lista: só as visíveis).
export function pedirFotos(ids: string[]): void {
  let novas = false;
  for (const id of ids) {
    if (valida(id) || pedindo.has(id)) continue;
    pendentes.add(id);
    novas = true;
  }
  if (novas && !timerPedido) timerPedido = setTimeout(buscarPendentes, JUNTAR_MS);
}

// Imagem não abriu: o link do WhatsApp vence em poucos dias. Pede um
// novo uma vez; se falhar de novo, fica a inicial por um tempo.
function linkFalhou(id: string): void {
  if (renovadas.has(id)) {
    cache.set(id, { url: null, ate: Date.now() + ESPERA_ERRO_MS, erro: true });
  } else {
    renovadas.add(id);
    cache.delete(id);
    pedirFotos([id]);
  }
  avisar(id);
}

// pedir: true = busca se não tiver (cabeçalho da conversa); a lista pede
// por pedirFotos, só as visíveis.
export function useFotoConversa(id: string, pedir = false): { url: string | null; aoErro: () => void } {
  const [, atualizar] = useState(0);
  useEffect(() => {
    const ouvir = () => atualizar((n) => n + 1);
    let lista = ouvintes.get(id);
    if (!lista) ouvintes.set(id, (lista = new Set()));
    lista.add(ouvir);
    // já pode estar no disco
    if (!cache.has(id)) carregarDisco().then(() => cache.has(id) && ouvir());
    if (pedir) pedirFotos([id]);
    return () => {
      lista.delete(ouvir);
      if (lista.size === 0) ouvintes.delete(id);
    };
  }, [id, pedir]);
  return { url: cache.get(id)?.url ?? null, aoErro: () => linkFalhou(id) };
}

// Logout: as fotos não ficam pro próximo usuário do aparelho.
export function limparFotosChat(): void {
  cache.clear();
  renovadas.clear();
  pendentes.clear();
  doDisco = Promise.resolve();
  AsyncStorage.removeItem(CHAVE).catch(() => {});
}
