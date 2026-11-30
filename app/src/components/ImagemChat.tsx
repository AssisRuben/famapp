import React from 'react';
import { Image, ImageStyle, StyleProp } from 'react-native';
import type * as ExpoImage from 'expo-image';
import { TEM_EXPO_IMAGE } from '../lib/cacheImagens';

export interface ImagemChatProps {
  url: string;
  // identifica o arquivo no cache: o link muda, o caminho não
  path: string;
  estilo: StyleProp<ImageStyle>;
  ajuste: 'cover' | 'contain';
  aoErro?: () => void;
}

// Android/iOS: expo-image com cache em disco pelo CAMINHO do arquivo, então
// foto já vista abre sem baixar, mesmo com link novo. APK antigo (sem o
// módulo) cai no Image comum. No navegador vale ImagemChat.web.tsx.
export function ImagemChat({ url, path, estilo, ajuste, aoErro }: ImagemChatProps) {
  if (!TEM_EXPO_IMAGE) {
    return <Image source={{ uri: url }} style={estilo} resizeMode={ajuste} onError={aoErro} />;
  }
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  const { Image: ImagemComCache }: typeof ExpoImage = require('expo-image');
  return (
    <ImagemComCache
      source={{ uri: url, cacheKey: path }}
      style={estilo}
      contentFit={ajuste}
      cachePolicy="disk"
      recyclingKey={path}
      onError={aoErro}
    />
  );
}
