import React from 'react';
import { StyleSheet, Text, View } from 'react-native';
import { ImagemChat } from './ImagemChat';
import { useFotoConversa } from '../lib/fotosChat';
import { colors } from '../theme/colors';

interface Props {
  conversaId: string;
  // para a inicial, quando não há foto
  nome: string;
  tamanho?: number;
  // true = busca a foto se ainda não tiver (a lista pede só as visíveis)
  pedir?: boolean;
}

// Foto do WhatsApp do cliente; sem foto (ou escondida), a inicial.
export function AvatarConversa({ conversaId, nome, tamanho = 42, pedir = false }: Props) {
  const { url, aoErro } = useFotoConversa(conversaId, pedir);
  const redondo = { width: tamanho, height: tamanho, borderRadius: tamanho / 2 };
  if (url) {
    // cache pelo endereço sem a assinatura: o link muda, a foto não
    return <ImagemChat url={url} path={url.split('?')[0]} estilo={[styles.foto, redondo]} ajuste="cover" aoErro={aoErro} />;
  }
  const inicial = nome.replace(/^[^0-9A-Za-zÀ-ÿ]+/, '').charAt(0).toUpperCase() || '?';
  return (
    <View style={[styles.avatar, redondo]}>
      <Text style={[styles.inicial, { fontSize: Math.round(tamanho * 0.4) }]}>{inicial}</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  foto: { backgroundColor: colors.border },
  avatar: { backgroundColor: colors.navyLight, alignItems: 'center', justifyContent: 'center' },
  inicial: { color: colors.white, fontWeight: '700' },
});
