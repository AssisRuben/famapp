import { useCallback, useEffect, useState } from 'react';
import { Platform } from 'react-native';
import { requireOptionalNativeModule } from 'expo';
import type * as DocumentPicker from 'expo-document-picker';
import { repository } from '../data';
import { escolherImagem, OrigemImagem } from './imagem';
import { reduzirFoto, tamanhoArquivo } from './reduzirFoto';

// Mesmo limite do bucket "chat" (supabase/migracao_chat_midia.sql).
export const LIMITE_BYTES = 16 * 1024 * 1024;

export interface ArquivoEscolhido {
  uri: string;
  mime: string;
  extensao: string;
  nome: string | null;
  // em bytes, quando o seletor informa
  tamanho?: number | null;
}

// Mesmo cuidado do audioChat.ts: módulo nativo que o APK antigo não tem.
const TEM_DOCUMENTOS = Platform.OS === 'web' || requireOptionalNativeModule('ExpoDocumentPicker') != null;

export function suportaDocumento(): boolean {
  return TEM_DOCUMENTOS;
}

export async function escolherFoto(origem: OrigemImagem): Promise<ArquivoEscolhido | null> {
  const uri = await escolherImagem(
    origem,
    origem === 'camera'
      ? 'Precisamos de acesso à câmera para fotografar.'
      : 'Precisamos de acesso às fotos para enviar.'
  );
  if (!uri) return null;

  const foto = await reduzirFoto(uri);
  const tamanho = await tamanhoArquivo(foto.uri);
  if (tamanho != null && tamanho > LIMITE_BYTES) throw new Error('A foto passa de 16 MB.');
  return { uri: foto.uri, mime: foto.mime, extensao: foto.mime === 'image/png' ? 'png' : 'jpg', nome: null };
}

export async function escolherPdf(): Promise<ArquivoEscolhido | null> {
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  const picker: typeof DocumentPicker = require('expo-document-picker');
  const resultado = await picker.getDocumentAsync({ type: 'application/pdf', multiple: false, base64: false });
  if (resultado.canceled) return null;
  const arquivo = resultado.assets[0];
  // o filtro do seletor é só sugestão: dá pra escolher "todos os arquivos"
  if (arquivo.mimeType !== 'application/pdf' && !/\.pdf$/i.test(arquivo.name)) {
    throw new Error('Escolha um arquivo PDF.');
  }
  if ((arquivo.size ?? 0) > LIMITE_BYTES) throw new Error('O PDF passa de 16 MB.');
  return { uri: arquivo.uri, mime: 'application/pdf', extensao: 'pdf', nome: arquivo.name, tamanho: arquivo.size ?? null };
}

// ---------- LINKS TEMPORÁRIOS ----------
// O link vale 1 h e é reaproveitado por 50 min: link novo = navegador
// baixa o arquivo de novo. No navegador fica também na sessionStorage
// (some ao fechar a aba), pra sobreviver a um F5.

const VALIDADE_MS = 50 * 60 * 1000;
const CHAVE_SESSAO = 'farmapp.chat.links';
const ESPERA_LOTE_MS = 15;

interface LinkGuardado {
  url: string;
  expira: number;
}

const links = new Map<string, LinkGuardado>();
// Arquivo que saiu deste aparelho: usa o original em vez de baixar de volta.
const locais = new Map<string, string>();

function sessao(): Storage | null {
  try {
    return Platform.OS === 'web' ? window.sessionStorage : null;
  } catch {
    return null; // navegador com armazenamento bloqueado
  }
}

try {
  const salvo = sessao()?.getItem(CHAVE_SESSAO);
  if (salvo) {
    for (const [path, link] of Object.entries(JSON.parse(salvo) as Record<string, LinkGuardado>)) {
      if (link.expira > Date.now()) links.set(path, link);
    }
  }
} catch {
  // conteúdo estragado: começa do zero
}

function salvarSessao(): void {
  try {
    const vivos = [...links].filter(([, l]) => l.expira > Date.now());
    sessao()?.setItem(CHAVE_SESSAO, JSON.stringify(Object.fromEntries(vivos)));
  } catch {
    // sem espaço: fica só na memória
  }
}

export function semearUrlLocal(path: string, uri: string): void {
  locais.set(path, uri);
}

export function urlPronta(path: string): string | null {
  const local = locais.get(path);
  if (local) return local;
  const link = links.get(path);
  return link && link.expira > Date.now() ? link.url : null;
}

export function esquecerUrl(path: string): void {
  locais.delete(path);
  links.delete(path);
}

// Junta os pedidos feitos quase ao mesmo tempo numa chamada só.
let lote: Map<string, { promessa: Promise<string>; ok: (u: string) => void; falhou: (e: unknown) => void }> | null = null;
const emAndamento = new Map<string, Promise<string>>();

function enviarLote(): void {
  const atual = lote;
  lote = null;
  if (!atual) return;
  repository
    .getUrlsMidiaChat([...atual.keys()])
    .then((urls) => {
      for (const [path, pedido] of atual) {
        const url = urls[path];
        if (url) {
          links.set(path, { url, expira: Date.now() + VALIDADE_MS });
          pedido.ok(url);
        } else {
          pedido.falhou(new Error('Arquivo não encontrado.'));
        }
      }
      salvarSessao();
    })
    .catch((erro) => atual.forEach((pedido) => pedido.falhou(erro)))
    .finally(() => atual.forEach((_, path) => emAndamento.delete(path)));
}

export function urlMidia(path: string): Promise<string> {
  const pronta = urlPronta(path);
  if (pronta) return Promise.resolve(pronta);
  const pendente = emAndamento.get(path);
  if (pendente) return pendente;

  if (!lote) {
    lote = new Map();
    setTimeout(enviarLote, ESPERA_LOTE_MS);
  }
  let ok!: (u: string) => void;
  let falhou!: (e: unknown) => void;
  const promessa = new Promise<string>((res, rej) => {
    ok = res;
    falhou = rej;
  });
  lote.set(path, { promessa, ok, falhou });
  emAndamento.set(path, promessa);
  return promessa;
}

// Ao abrir a conversa: um pedido só pra todos os arquivos dela, e o play
// do áudio não espera mais o link.
export function preCarregarUrls(paths: string[]): void {
  paths.forEach((p) => {
    urlMidia(p).catch(() => {});
  });
}

// Chamada no logout (AuthContext).
export function limparLinksMidia(): void {
  links.clear();
  locais.clear();
  try {
    sessao()?.removeItem(CHAVE_SESSAO);
  } catch {
    // nada a limpar
  }
}

// renovar(): o arquivo não abriu (link vencido, original apagado do
// aparelho) — pede um link novo, uma vez só por arquivo na tela.
export function useUrlMidia(path: string): { url: string | null; falhou: boolean; renovar: () => void } {
  const [estado, setEstado] = useState(() => ({ path, url: urlPronta(path), tentativas: 0, falhou: false }));
  const atual = estado.path === path ? estado : { path, url: urlPronta(path), tentativas: 0, falhou: false };

  useEffect(() => {
    if (atual.url || atual.falhou) return;
    let vivo = true;
    urlMidia(path)
      .then((url) => vivo && setEstado({ path, url, tentativas: atual.tentativas, falhou: false }))
      .catch(() => vivo && setEstado({ path, url: null, tentativas: atual.tentativas, falhou: true }));
    return () => {
      vivo = false;
    };
  }, [path, atual.url, atual.falhou, atual.tentativas]);

  const renovar = useCallback(() => {
    setEstado((e) => {
      const tentativas = e.path === path ? e.tentativas : 0;
      if (tentativas >= 1) return { path, url: null, tentativas, falhou: true };
      esquecerUrl(path);
      return { path, url: null, tentativas: tentativas + 1, falhou: false };
    });
  }, [path]);

  return { url: atual.url, falhou: atual.falhou, renovar };
}
