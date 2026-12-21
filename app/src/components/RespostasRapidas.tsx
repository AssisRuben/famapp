import React, { useEffect, useRef, useState } from 'react';
import {
  ActivityIndicator,
  KeyboardAvoidingView,
  Modal,
  Platform,
  Pressable,
  ScrollView,
  StyleSheet,
  Switch,
  Text,
  TextInput,
  View,
} from 'react-native';
import { Ionicons } from '@expo/vector-icons';
import { repository } from '../data';
import { alertar, confirmar } from '../lib/alert';
import { normalizarAtalho } from '../lib/respostasRapidas';
import { colors } from '../theme/colors';
import { RespostaRapida } from '../types/domain';

const mensagemErro = (erro: unknown) => (erro instanceof Error ? erro.message : 'Tente novamente.');

interface SugestoesProps {
  sugestoes: RespostaRapida[];
  selecionada: number;
  termo: string;
  // nenhuma cadastrada (nem da loja nem pessoal)
  semNenhuma: boolean;
  aoEscolher: (r: RespostaRapida) => void;
  aoGerenciar: () => void;
}

// Lista que abre ao digitar "/", logo acima do campo.
export function SugestoesRespostas({ sugestoes, selecionada, termo, semNenhuma, aoEscolher, aoGerenciar }: SugestoesProps) {
  const rolagem = useRef<ScrollView>(null);
  const posicoes = useRef<number[]>([]);

  // setas do teclado (PC): mantém a escolhida à vista
  useEffect(() => {
    const y = posicoes.current[selecionada];
    if (y != null) rolagem.current?.scrollTo({ y: Math.max(0, y - 40), animated: false });
  }, [selecionada]);

  return (
    <View style={styles.sugestoes}>
      {sugestoes.length === 0 ? (
        <Text style={styles.sugestoesVazio}>
          {semNenhuma ? 'Você ainda não tem respostas rápidas.' : `Nenhuma resposta com /${termo}.`}
        </Text>
      ) : (
        <ScrollView ref={rolagem} style={styles.sugestoesLista} keyboardShouldPersistTaps="always">
          {sugestoes.map((r, i) => (
            <Pressable
              key={r.id}
              style={[styles.sugestao, i === selecionada && styles.sugestaoSelecionada]}
              onLayout={(e) => {
                posicoes.current[i] = e.nativeEvent.layout.y;
              }}
              onPress={() => aoEscolher(r)}
            >
              <View style={styles.linha}>
                <Text style={styles.atalho}>/{r.atalho}</Text>
                <Text style={styles.etiqueta}>{r.daLoja ? 'Loja' : 'Minha'}</Text>
              </View>
              <Text style={styles.previa} numberOfLines={1}>
                {r.texto}
              </Text>
            </Pressable>
          ))}
        </ScrollView>
      )}
      <Pressable onPress={aoGerenciar} hitSlop={6} style={styles.gerenciar}>
        <Ionicons name="settings-outline" size={14} color={colors.navy} />
        <Text style={styles.gerenciarTexto}>{semNenhuma ? 'Cadastrar respostas rápidas' : 'Gerenciar respostas rápidas'}</Text>
      </Pressable>
    </View>
  );
}

interface GerenciarProps {
  respostas: RespostaRapida[];
  ehGestor: boolean;
  aoFechar: () => void;
  // recarrega a lista depois de salvar/apagar
  aoMudar: () => Promise<void>;
}

interface Edicao {
  id: string | null;
  atalho: string;
  texto: string;
  daLoja: boolean;
}

export function GerenciarRespostas({ respostas, ehGestor, aoFechar, aoMudar }: GerenciarProps) {
  const [edicao, setEdicao] = useState<Edicao | null>(null);
  const [salvando, setSalvando] = useState(false);

  const minhas = respostas.filter((r) => !r.daLoja);
  const daLoja = respostas.filter((r) => r.daLoja);
  const podeEditar = (r: RespostaRapida) => !r.daLoja || ehGestor;

  const salvar = async () => {
    if (!edicao || salvando) return;
    if (!edicao.atalho) {
      alertar('Falta o atalho', 'Ex.: ob, horario, wanessa.');
      return;
    }
    if (!edicao.texto.trim()) {
      alertar('Falta a mensagem');
      return;
    }
    setSalvando(true);
    try {
      await repository.salvarRespostaRapida(edicao.id, edicao.atalho, edicao.texto, edicao.daLoja);
      await aoMudar();
      setEdicao(null);
    } catch (e) {
      alertar('Não foi possível salvar', mensagemErro(e));
    } finally {
      setSalvando(false);
    }
  };

  const apagar = (r: RespostaRapida) =>
    confirmar(
      `Apagar /${r.atalho}?`,
      r.daLoja ? 'Ela some para todos da loja.' : 'Ela some da sua lista.',
      async () => {
        try {
          await repository.apagarRespostaRapida(r.id);
          await aoMudar();
        } catch (e) {
          alertar('Não foi possível apagar', mensagemErro(e));
        }
      },
      { textoConfirmar: 'Apagar' }
    );

  const grupo = (titulo: string, lista: RespostaRapida[], vazio: string) => (
    <View style={styles.grupo}>
      <Text style={styles.grupoTitulo}>{titulo}</Text>
      {lista.length === 0 && <Text style={styles.detalhe}>{vazio}</Text>}
      {lista.map((r) => (
        <View key={r.id} style={styles.item}>
          <View style={styles.flex}>
            <Text style={styles.atalho}>/{r.atalho}</Text>
            <Text style={styles.itemTexto} numberOfLines={3}>
              {r.texto}
            </Text>
          </View>
          {podeEditar(r) && (
            <>
              <Pressable
                hitSlop={8}
                onPress={() => setEdicao({ id: r.id, atalho: r.atalho, texto: r.texto, daLoja: r.daLoja })}
                accessibilityLabel={`Editar /${r.atalho}`}
              >
                <Ionicons name="create-outline" size={20} color={colors.navy} />
              </Pressable>
              <Pressable hitSlop={8} onPress={() => apagar(r)} accessibilityLabel={`Apagar /${r.atalho}`}>
                <Ionicons name="trash-outline" size={20} color={colors.red} />
              </Pressable>
            </>
          )}
        </View>
      ))}
    </View>
  );

  return (
    <Modal visible transparent animationType="fade" onRequestClose={edicao ? () => setEdicao(null) : aoFechar}>
      {/* Modal fica fora do KeyboardAvoidingView do chat: sem este, o campo
          Mensagem e o botão Salvar ficavam debaixo do teclado no Android. */}
      <KeyboardAvoidingView style={styles.flex} behavior={Platform.OS === 'ios' ? 'padding' : 'height'}>
      <View style={styles.fundo}>
        <View style={styles.janela}>
          {edicao ? (
            <ScrollView contentContainerStyle={styles.conteudo} keyboardShouldPersistTaps="handled">
              <Text style={styles.titulo}>{edicao.id ? 'Editar resposta' : 'Nova resposta'}</Text>
              <Text style={styles.rotulo}>Atalho</Text>
              <View style={styles.campoAtalho}>
                <Text style={styles.barra}>/</Text>
                <TextInput
                  style={styles.atalhoInput}
                  value={edicao.atalho}
                  onChangeText={(t) => setEdicao({ ...edicao, atalho: normalizarAtalho(t) })}
                  placeholder="ob"
                  placeholderTextColor={colors.textMuted}
                  autoCapitalize="none"
                  autoCorrect={false}
                  autoFocus={!edicao.id}
                />
              </View>
              <Text style={styles.rotulo}>Mensagem</Text>
              <TextInput
                style={styles.textoInput}
                value={edicao.texto}
                onChangeText={(t) => setEdicao({ ...edicao, texto: t })}
                placeholder="Obrigado, foi um prazer te atender."
                placeholderTextColor={colors.textMuted}
                multiline
                maxLength={4000}
              />
              <Text style={styles.detalhe}>
                Use {'{cliente}'} para o primeiro nome do cliente e {'{vendedor}'} para o nome de quem está atendendo.
              </Text>
              {ehGestor && !edicao.id && (
                <View style={styles.linha}>
                  <View style={styles.flex}>
                    <Text style={styles.rotulo}>Para toda a loja</Text>
                    <Text style={styles.detalhe}>
                      {edicao.daLoja ? 'Todos os vendedores vão ver e usar.' : 'Só você vai ver.'}
                    </Text>
                  </View>
                  <Switch
                    value={edicao.daLoja}
                    onValueChange={(v) => setEdicao({ ...edicao, daLoja: v })}
                    trackColor={{ false: colors.border, true: colors.success }}
                  />
                </View>
              )}
              <View style={styles.botoes}>
                <Pressable style={styles.botao} onPress={() => setEdicao(null)} disabled={salvando}>
                  <Text style={styles.botaoTexto}>Cancelar</Text>
                </Pressable>
                <Pressable style={[styles.botao, styles.botaoForte]} onPress={salvar} disabled={salvando}>
                  {salvando ? (
                    <ActivityIndicator size="small" color={colors.white} />
                  ) : (
                    <Text style={[styles.botaoTexto, styles.botaoTextoForte]}>Salvar</Text>
                  )}
                </Pressable>
              </View>
            </ScrollView>
          ) : (
            <ScrollView contentContainerStyle={styles.conteudo}>
              <View style={styles.linha}>
                <Text style={[styles.titulo, styles.flex]}>Respostas rápidas</Text>
                <Pressable onPress={aoFechar} hitSlop={10} accessibilityLabel="Fechar">
                  <Ionicons name="close" size={24} color={colors.navy} />
                </Pressable>
              </View>
              <Text style={styles.detalhe}>Na conversa, digite / e o atalho. Ex.: /ob</Text>
              <Pressable
                style={[styles.botao, styles.botaoForte, styles.nova]}
                onPress={() => setEdicao({ id: null, atalho: '', texto: '', daLoja: false })}
              >
                <Ionicons name="add" size={18} color={colors.white} />
                <Text style={[styles.botaoTexto, styles.botaoTextoForte]}>Nova resposta</Text>
              </Pressable>
              {grupo('Minhas', minhas, 'Nenhuma ainda. Só você vê as suas.')}
              {grupo(
                'Da loja',
                daLoja,
                ehGestor ? 'Nenhuma ainda. Ao criar, ligue "Para toda a loja".' : 'Nenhuma ainda. O gestor cadastra.'
              )}
            </ScrollView>
          )}
        </View>
      </View>
      </KeyboardAvoidingView>
    </Modal>
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
  linha: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  sugestoes: {
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
    paddingHorizontal: 8,
    paddingTop: 6,
  },
  sugestoesLista: { maxHeight: 240 },
  sugestoesVazio: { fontSize: 13, color: colors.textSecondary, padding: 8 },
  sugestao: { paddingHorizontal: 8, paddingVertical: 7, borderRadius: 8 },
  sugestaoSelecionada: { backgroundColor: '#E8EEF6' },
  atalho: { fontSize: 14, fontWeight: '700', color: colors.navy },
  etiqueta: { fontSize: 10, fontWeight: '700', color: colors.textSecondary, textTransform: 'uppercase' },
  previa: { fontSize: 13, color: colors.textSecondary, marginTop: 1 },
  gerenciar: { flexDirection: 'row', alignItems: 'center', gap: 5, alignSelf: 'flex-start', padding: 8 },
  gerenciarTexto: { fontSize: 12, fontWeight: '600', color: colors.navy },
  fundo: { flex: 1, backgroundColor: 'rgba(0,0,0,0.45)', alignItems: 'center', justifyContent: 'center', padding: 16 },
  janela: { width: '100%', maxWidth: 520, maxHeight: '90%', backgroundColor: colors.white, borderRadius: 14 },
  conteudo: { padding: 16, gap: 10 },
  titulo: { fontSize: 16, fontWeight: '700', color: colors.textPrimary },
  rotulo: { fontSize: 13, fontWeight: '700', color: colors.textPrimary },
  detalhe: { fontSize: 12, color: colors.textSecondary },
  nova: { flexDirection: 'row', alignItems: 'center', justifyContent: 'center', gap: 6 },
  grupo: { gap: 6, marginTop: 6 },
  grupoTitulo: { fontSize: 12, fontWeight: '700', color: colors.textSecondary, textTransform: 'uppercase' },
  item: {
    flexDirection: 'row',
    alignItems: 'flex-start',
    gap: 14,
    paddingVertical: 8,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderBottomColor: colors.border,
  },
  itemTexto: { fontSize: 13, color: colors.textPrimary, marginTop: 2 },
  campoAtalho: {
    flexDirection: 'row',
    alignItems: 'center',
    borderWidth: 1,
    borderColor: colors.border,
    borderRadius: 8,
    backgroundColor: colors.background,
    paddingHorizontal: 12,
  },
  barra: { fontSize: 15, fontWeight: '700', color: colors.navy },
  atalhoInput: { flex: 1, paddingVertical: 9, paddingHorizontal: 4, fontSize: 15, color: colors.textPrimary },
  textoInput: {
    minHeight: 90,
    maxHeight: 220,
    borderWidth: 1,
    borderColor: colors.border,
    borderRadius: 8,
    backgroundColor: colors.background,
    paddingHorizontal: 12,
    paddingVertical: 9,
    fontSize: 15,
    color: colors.textPrimary,
    textAlignVertical: 'top',
  },
  botoes: { flexDirection: 'row', justifyContent: 'flex-end', gap: 10, marginTop: 4 },
  botao: {
    borderWidth: 1,
    borderColor: colors.navy,
    borderRadius: 8,
    paddingHorizontal: 14,
    paddingVertical: 9,
    minWidth: 90,
    alignItems: 'center',
  },
  botaoForte: { backgroundColor: colors.navy },
  botaoTexto: { color: colors.navy, fontWeight: '700', fontSize: 13 },
  botaoTextoForte: { color: colors.white },
});
