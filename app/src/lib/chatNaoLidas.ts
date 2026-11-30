import { useEffect, useRef, useState } from 'react';
import { AppState, Platform } from 'react-native';
import { repository } from '../data';
import { MudancaChat } from '../types/domain';

// Recarrega por tempo além do Realtime: se a conexão em tempo real
// cair, o chat não fica parado.
export const INTERVALO_RECARGA_MS = 30000;
const ESPERA_MS = 200;

// Uma conexão em tempo real só, dividida entre o contador do menu e a
// tela do chat. Junta rajadas (uma mensagem gera 2-4 eventos).
type Ouvinte = (mudancas: MudancaChat[]) => void;
const ouvintes = new Set<Ouvinte>();
let parar: (() => void) | null = null;
let fila: MudancaChat[] = [];
let timer: ReturnType<typeof setTimeout> | null = null;

export function ouvirChat(ouvinte: Ouvinte): () => void {
  ouvintes.add(ouvinte);
  if (!parar) {
    parar = repository.assinarChat((mudanca) => {
      fila.push(mudanca);
      if (timer) return;
      timer = setTimeout(() => {
        timer = null;
        const lote = fila;
        fila = [];
        ouvintes.forEach((o) => o(lote));
      }, ESPERA_MS);
    });
  }
  return () => {
    ouvintes.delete(ouvinte);
    if (ouvintes.size > 0) return;
    parar?.();
    parar = null;
    if (timer) clearTimeout(timer);
    timer = null;
    fila = [];
  };
}

let audio: AudioContext | null = null;

// Bipe curto no navegador (PC do balcão). O navegador só libera som
// depois do primeiro clique na página — antes disso, fica mudo.
function bipe(frequencia: number, atraso: number): void {
  if (Platform.OS !== 'web') return;
  try {
    audio = audio ?? new AudioContext();
    if (audio.state === 'suspended') audio.resume().catch(() => {});
    const inicio = audio.currentTime + atraso;
    const oscilador = audio.createOscillator();
    const volume = audio.createGain();
    oscilador.frequency.value = frequencia;
    volume.gain.setValueAtTime(0.15, inicio);
    volume.gain.exponentialRampToValueAtTime(0.001, inicio + 0.35);
    oscilador.connect(volume).connect(audio.destination);
    oscilador.start(inicio);
    oscilador.stop(inicio + 0.35);
  } catch {
    // sem áudio disponível, o badge continua avisando
  }
}

function tocarAviso(): void {
  bipe(880, 0);
}

// Cliente sem resposta: três bipes graves, pra não confundir com mensagem nova.
export function tocarAlertaEspera(): void {
  [0, 0.4, 0.8].forEach((atraso) => bipe(520, atraso));
}

// Total de mensagens não lidas da loja.
export function useChatNaoLidas(): number {
  const [total, setTotal] = useState(0);
  const anterior = useRef<number | null>(null);

  useEffect(() => {
    let vivo = true;
    const carregar = async () => {
      try {
        const novo = await repository.contarNaoLidasChat();
        if (!vivo) return;
        if (anterior.current != null && novo > anterior.current) tocarAviso();
        anterior.current = novo;
        setTotal(novo);
      } catch {
        // chat ainda não instalado no banco ou sem rede: só não mostra badge
      }
    };
    carregar();
    // o contador mora na conversa: mudança só de mensagem (entregue,
    // lida, download) não altera e não precisa consultar
    const pararDeOuvir = ouvirChat((mudancas) => {
      if (mudancas.some((m) => m.tipo !== 'mensagem')) carregar();
    });
    const intervalo = setInterval(carregar, INTERVALO_RECARGA_MS);
    const estado = AppState.addEventListener('change', (s) => {
      if (s === 'active') carregar();
    });
    return () => {
      vivo = false;
      pararDeOuvir();
      clearInterval(intervalo);
      estado.remove();
    };
  }, []);

  return total;
}
