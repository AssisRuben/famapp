import { useEffect, useMemo, useRef, useState } from 'react';
import { AppState } from 'react-native';
import { repository } from '../data';
import { ConversaChat, Profile } from '../types/domain';
import { INTERVALO_RECARGA_MS, ouvirChat, tocarAlertaEspera } from './chatNaoLidas';

// Uma espera é a conversa + quando começou: se o cliente voltar a esperar
// depois de respondido, é outra e avisa de novo.
function chave(c: ConversaChat): string {
  return `${c.id}|${c.esperandoDesde}`;
}

// Clientes sem resposta há mais do que o limite (o banco decide, já
// descontando a loja fechada). Vendedor é avisado do que é dele ou está na
// fila; gestor, de tudo.
export function useEsperasAtrasadas(profile: Profile | null): {
  atrasadas: ConversaChat[];
  dispensar: () => void;
} {
  const [todas, setTodas] = useState<ConversaChat[]>([]);
  const [dispensadas, setDispensadas] = useState<Set<string>>(() => new Set());
  const jaTocou = useRef<Set<string>>(new Set());

  useEffect(() => {
    let vivo = true;
    const carregar = async () => {
      try {
        const lista = await repository.getAtrasadasChat();
        if (vivo) setTodas(lista);
      } catch {
        // migração de alertas ainda não instalada ou sem rede: sem aviso
      }
    };
    carregar();
    const pararDeOuvir = ouvirChat((mudancas) => {
      // quem está esperando mora na conversa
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

  const minhas = useMemo(
    () =>
      todas.filter(
        (c) => profile?.role === 'gestor' || c.responsavelId == null || c.responsavelId === profile?.id
      ),
    [todas, profile?.id, profile?.role]
  );

  useEffect(() => {
    const novas = minhas.map(chave).filter((k) => !jaTocou.current.has(k));
    if (novas.length === 0) return;
    novas.forEach((k) => jaTocou.current.add(k));
    tocarAlertaEspera();
  }, [minhas]);

  const atrasadas = useMemo(() => minhas.filter((c) => !dispensadas.has(chave(c))), [minhas, dispensadas]);
  const dispensar = () => setDispensadas((d) => new Set([...d, ...minhas.map(chave)]));
  return { atrasadas, dispensar };
}
