import { useSyncExternalStore } from 'react';
import { repository } from '../data';
import { EnviarMidiaChatInput, MensagemChat } from '../types/domain';
import { semearUrlLocal } from './midiaChat';

// Fila local de envios (texto, voz, foto, PDF): o balão aparece na hora
// e some quando a mensagem de verdade chega do banco. Vive fora da tela
// pra não perder um envio ao trocar de conversa.

export interface EnvioLocal {
  conversaId: string;
  // mídia: caminho final no Storage; igual no balão local e na mensagem do banco
  path: string | null;
  // texto: id da mensagem no banco, depois que ela entrou
  idBanco: string | null;
  mensagem: MensagemChat;
  // null = texto
  input: EnviarMidiaChatInput | null;
}

let envios: EnvioLocal[] = [];
const ouvintes = new Set<() => void>();
// Textos da mesma conversa entram no banco um de cada vez, na ordem em
// que foram digitados (o banco ordena o envio ao WhatsApp pelo id).
const filasTexto = new Map<string, Promise<void>>();

function mudar(novos: EnvioLocal[]): void {
  envios = novos;
  ouvintes.forEach((o) => o());
}

function alterar(id: string, mudanca: (e: EnvioLocal) => EnvioLocal): void {
  mudar(envios.map((e) => (e.mensagem.id === id ? mudanca(e) : e)));
}

export function ehEnvioLocal(mensagemId: string): boolean {
  return mensagemId.startsWith('local-');
}

// A mensagem do banco que corresponde a este envio já está na lista?
export function envioNoBanco(e: EnvioLocal, idsBanco: Set<string>, pathsBanco: Set<string | null>): boolean {
  return (e.path != null && pathsBanco.has(e.path)) || (e.idBanco != null && idsBanco.has(e.idBanco));
}

// Chave da lista: a mesma antes e depois de o envio entrar no banco.
export function chaveMensagem(m: MensagemChat): string {
  return m.direcao === 'enviada' && m.midiaPath?.startsWith('enviadas/') ? m.midiaPath : m.id;
}

async function executarMidia(id: string, envio: EnvioLocal, input: EnviarMidiaChatInput): Promise<void> {
  // Mesmo caminho nas novas tentativas: o banco reconhece e não manda
  // em dobro se a primeira já tinha entrado.
  const path = envio.path ?? (await repository.novoCaminhoMidiaChat(input.extensao));
  semearUrlLocal(path, input.uri);
  // caminho final já no balão local: mesma chave da mensagem do banco
  // (chaveMensagem), então o balão não é remontado quando ela chega
  alterar(id, (e) => ({ ...e, path, mensagem: { ...e.mensagem, midiaPath: path } }));
  await repository.enviarMidiaChat(envio.conversaId, path, input);
  alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'pendente' } }));
}

function executarTexto(id: string, envio: EnvioLocal): Promise<void> {
  const anterior = filasTexto.get(envio.conversaId) ?? Promise.resolve();
  const proxima = anterior.then(async () => {
    // descartado ou saiu no logout enquanto esperava a vez
    if (!envios.some((e) => e.mensagem.id === id)) return;
    const idBanco = await repository.enviarTextoChat(envio.conversaId, envio.mensagem.texto ?? '', envio.mensagem.respostaId);
    if (idBanco == null) {
      // sem id não dá pra casar com a do banco: o tempo real / recarga traz
      removerEnvios([id]);
      return;
    }
    alterar(id, (e) => ({ ...e, idBanco, mensagem: { ...e.mensagem, status: 'pendente' } }));
  });
  const fim = proxima.catch(() => {});
  filasTexto.set(envio.conversaId, fim);
  fim.then(() => {
    if (filasTexto.get(envio.conversaId) === fim) filasTexto.delete(envio.conversaId);
  });
  return proxima;
}

async function executar(id: string): Promise<void> {
  const envio = envios.find((e) => e.mensagem.id === id);
  if (!envio) return;
  alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'enviando', erro: null } }));
  try {
    if (envio.input) await executarMidia(id, envio, envio.input);
    else await executarTexto(id, envio);
  } catch (erro) {
    const texto = erro instanceof Error ? erro.message : 'Não foi possível enviar.';
    alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'falhou', erro: texto } }));
  }
}

function novoId(): string {
  return `local-${Date.now()}-${Math.round(Math.random() * 1e6)}`;
}

// Campos da citada copiados da mensagem respondida: o balão local já sai
// igual ao que vem do banco (vw_chat_mensagens).
export function camposResposta(citada: MensagemChat | null | undefined) {
  return {
    respostaId: citada?.id ?? null,
    respostaDirecao: citada?.direcao ?? null,
    respostaTipo: citada?.tipo ?? null,
    respostaTexto: citada?.texto ?? null,
    respostaAutor: citada?.direcao === 'enviada' ? citada.nomeAutor : null,
    respostaApagada: false,
  };
}

export const SEM_EDICAO = {
  editadaEm: null,
  apagadaEm: null,
  acaoStatus: null,
  acaoErro: null,
  textoOriginal: null,
} as const;

function balaoLocal(
  id: string,
  tipo: MensagemChat['tipo'],
  texto: string | null,
  citada: MensagemChat | null | undefined
): MensagemChat {
  return {
    id,
    direcao: 'enviada',
    tipo,
    texto,
    status: 'enviando',
    erro: null,
    nomeAutor: null,
    criadoEm: new Date().toISOString(),
    midiaPath: null,
    midiaSegundos: null,
    midiaStatus: null,
    midiaNome: null,
    ...camposResposta(citada),
    ...SEM_EDICAO,
  };
}

// citada: responde em cima dela (só mensagem que já está no banco)
export function enviarTexto(conversaId: string, texto: string, citada?: MensagemChat | null): void {
  const id = novoId();
  mudar([
    ...envios,
    { conversaId, path: null, idBanco: null, input: null, mensagem: balaoLocal(id, 'texto', texto, citada) },
  ]);
  executar(id);
}

export function enviarMidia(conversaId: string, entrada: EnviarMidiaChatInput, citada?: MensagemChat | null): void {
  const id = novoId();
  const input: EnviarMidiaChatInput = { ...entrada, respostaId: citada?.id ?? null };
  const tipo = input.mime.startsWith('audio/') ? 'audio' : input.mime.startsWith('image/') ? 'imagem' : 'documento';
  semearUrlLocal(id, input.uri);
  mudar([
    ...envios,
    {
      conversaId,
      path: null,
      idBanco: null,
      input,
      mensagem: {
        ...balaoLocal(id, tipo, input.texto || null, citada),
        midiaPath: id,
        midiaSegundos: input.segundos ?? null,
        midiaStatus: 'pronta',
        midiaNome: input.nome ?? null,
      },
    },
  ]);
  executar(id);
}

export function tentarEnvioDeNovo(id: string): void {
  const envio = envios.find((e) => e.mensagem.id === id);
  if (envio?.mensagem.status === 'falhou') executar(id);
}

export function removerEnvios(ids: string[]): void {
  if (ids.length === 0) return;
  mudar(envios.filter((e) => !ids.includes(e.mensagem.id)));
}

// Chamada no logout (AuthContext).
export function limparEnvios(): void {
  mudar([]);
}

export function useEnviosLocais(): EnvioLocal[] {
  return useSyncExternalStore(
    (o) => {
      ouvintes.add(o);
      return () => ouvintes.delete(o);
    },
    () => envios,
    () => envios
  );
}
