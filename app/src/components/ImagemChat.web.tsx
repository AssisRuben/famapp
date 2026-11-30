import React from 'react';
import { Image } from 'react-native';
import type { ImagemChatProps } from './ImagemChat';

export type { ImagemChatProps };

export function ImagemChat({ url, estilo, ajuste, aoErro }: ImagemChatProps) {
  return <Image source={{ uri: url }} style={estilo} resizeMode={ajuste} onError={aoErro} />;
}
