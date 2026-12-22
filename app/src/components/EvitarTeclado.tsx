import React, { useEffect, useRef, useState } from 'react';
import { Keyboard, LayoutAnimation, Platform, View, type ViewProps } from 'react-native';

// Container que abre espaço embaixo quando o teclado cobre parte dele.
//
// Por que não o KeyboardAvoidingView do React Native: ele compara o topo do
// teclado (medido na TELA) com a posição da própria view em relação ao PAI.
// Abaixo do cabeçalho e da barra de status, a conta dá menos do que o
// necessário e o campo fica debaixo do teclado (Android edge-to-edge, onde a
// janela não encolhe sozinha). Aqui a view é medida na tela no momento em que
// o teclado aparece, e o espaço é exatamente a parte coberta.
//
// Use em containers que ocupam o espaço disponível (flex: 1): o espaço entra
// como paddingBottom, sem mudar o tamanho externo da view. Se a janela já
// tiver encolhido sozinha (alguns aparelhos, iOS), a parte coberta é zero e
// nada muda.
export default function EvitarTeclado({ style, children, ...props }: ViewProps) {
  const ref = useRef<View>(null);
  const [espaco, setEspaco] = useState(0);

  useEffect(() => {
    if (Platform.OS === 'web') return;
    const aoMostrar = Platform.OS === 'ios' ? 'keyboardWillShow' : 'keyboardDidShow';
    const aoEsconder = Platform.OS === 'ios' ? 'keyboardWillHide' : 'keyboardDidHide';

    const mostrar = Keyboard.addListener(aoMostrar, (e) => {
      const topoTeclado = e.endCoordinates.screenY;
      ref.current?.measureInWindow((_x, y, _largura, altura) => {
        const coberto = Math.max(0, Math.round(y + altura - topoTeclado));
        setEspaco((atual) => {
          if (atual !== coberto) LayoutAnimation.configureNext(LayoutAnimation.Presets.easeInEaseOut);
          return coberto;
        });
      });
    });
    const esconder = Keyboard.addListener(aoEsconder, () => {
      setEspaco((atual) => {
        if (atual !== 0) LayoutAnimation.configureNext(LayoutAnimation.Presets.easeInEaseOut);
        return 0;
      });
    });
    return () => {
      mostrar.remove();
      esconder.remove();
    };
  }, []);

  return (
    <View ref={ref} style={[style, espaco > 0 ? { paddingBottom: espaco } : null]} {...props}>
      {children}
    </View>
  );
}
