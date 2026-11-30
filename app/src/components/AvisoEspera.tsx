import React from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';
import { Ionicons } from '@expo/vector-icons';
import { colors } from '../theme/colors';
import { nomeCurto } from '../lib/format';
import { ConversaChat } from '../types/domain';

interface AvisoEsperaProps {
  atrasadas: ConversaChat[];
  topo: number;
  aoAbrir: (conversa: ConversaChat) => void;
  aoDispensar: () => void;
}

// Faixa por cima de qualquer tela: no navegador não há push.
export function AvisoEspera({ atrasadas, topo, aoAbrir, aoDispensar }: AvisoEsperaProps) {
  if (atrasadas.length === 0) return null;
  const pior = atrasadas.reduce((a, b) => ((b.esperaMin ?? 0) > (a.esperaMin ?? 0) ? b : a));
  const nome = pior.nomeCliente ? nomeCurto(pior.nomeCliente) : pior.nomeWhatsapp || 'Um cliente';
  const outros = atrasadas.length - 1;
  return (
    <View style={[styles.faixa, { top: topo + 8 }]}>
      <Pressable
        style={styles.conteudo}
        onPress={() => aoAbrir(pior)}
        accessibilityRole="alert"
        accessibilityLabel={`${nome} está sem resposta há ${pior.esperaMin} minutos. Abrir conversa`}
      >
        <Ionicons name="alarm" size={22} color={colors.white} />
        <Text style={styles.texto} numberOfLines={2}>
          <Text style={styles.forte}>{nome}</Text> está sem resposta há {pior.esperaMin} min
          {outros > 0 ? ` · mais ${outros} ${outros === 1 ? 'cliente' : 'clientes'}` : ''}
        </Text>
        <Text style={styles.forte}>Abrir</Text>
      </Pressable>
      <Pressable onPress={aoDispensar} hitSlop={10} accessibilityLabel="Dispensar aviso">
        <Ionicons name="close" size={20} color={colors.white} />
      </Pressable>
    </View>
  );
}

const styles = StyleSheet.create({
  faixa: {
    position: 'absolute',
    alignSelf: 'center',
    left: 12,
    right: 12,
    maxWidth: 560,
    marginHorizontal: 'auto',
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    backgroundColor: '#B91C1C',
    borderRadius: 12,
    paddingVertical: 10,
    paddingHorizontal: 14,
    shadowColor: '#000',
    shadowOpacity: 0.25,
    shadowRadius: 8,
    shadowOffset: { width: 0, height: 3 },
    elevation: 8,
    zIndex: 10,
  },
  conteudo: { flex: 1, flexDirection: 'row', alignItems: 'center', gap: 10 },
  texto: { flex: 1, color: colors.white, fontSize: 14 },
  forte: { color: colors.white, fontWeight: '700' },
});
