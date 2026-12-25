// Aviso acima do campo do chat quando o vendedor escreve "não temos":
// o que o sistema mostra no estoque (supabase/migracao_chat_alternativas_falta.sql).
// "Usar" põe a frase com preço e "Posso mandar entregar?" no fim do texto;
// nada sai sem o vendedor enviar.
import React from 'react';
import { Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import { Ionicons } from '@expo/vector-icons';
import { colors } from '../theme/colors';
import { AlternativasFalta, ProdutoAlternativa } from '../types/domain';
import { formatBRL, formatDateHoraBR } from '../lib/format';
import { ROTULO_TIPO, fraseAlternativa, laboratorioLegivel, nomeLegivel, podeOferecer, temOpcao } from '../lib/faltaChat';

type Lista = 'equivalentes' | 'mesmoPrincipio' | 'parecidos';

interface Props {
  aviso: AlternativasFalta;
  // o primeiro "enviar" foi segurado porque há opção no estoque
  segurou: boolean;
  aoUsar: (frase: string, codigo: number) => void;
  aoFechar: () => void;
}

export function AvisoFalta({ aviso: recebido, segurou, aoUsar, aoFechar }: Props) {
  // sem certeza do produto, as listas seriam de outro produto: só o lembrete
  const aviso = recebido.certeza
    ? recebido
    : { ...recebido, comNome: [], equivalentes: [], mesmoPrincipio: [], parecidos: [] };
  const outraCaixa = aviso.mesmoPrincipio.filter((p) => p.soEmbalagem);
  const outraDose = aviso.mesmoPrincipio.filter((p) => !p.soEmbalagem);
  const algumaOpcao = temOpcao(aviso);

  return (
    <View style={styles.caixa}>
      <View style={styles.topo}>
        <Ionicons name="cube-outline" size={18} color="#92400E" />
        <Text style={styles.titulo}>Antes de dizer que não tem</Text>
        <Pressable onPress={aoFechar} hitSlop={10} accessibilityLabel="Fechar aviso de estoque">
          <Ionicons name="close" size={20} color={colors.textSecondary} />
        </Pressable>
      </View>

      {segurou && (
        <Text style={styles.segurou}>Tem opção no estoque. Toque em enviar de novo para mandar assim mesmo.</Text>
      )}

      {aviso.achou && aviso.certeza && aviso.termo ? (
        <Text style={styles.origem} numberOfLines={1}>
          {aviso.fonte === 'cliente' ? 'Pelo que o cliente escreveu: ' : 'Produto: '}“{nomeLegivel(aviso.termo)}”
        </Text>
      ) : null}

      <ScrollView style={styles.rolagem} contentContainerStyle={styles.rolagemConteudo} keyboardShouldPersistTaps="handled">
        {aviso.comNome.length > 0 && (
          <Secao titulo="O sistema mostra estoque deste produto. Confira no balcão:">
            {aviso.comNome.map((p) => (
              <Item key={p.codigo} produto={p} />
            ))}
          </Secao>
        )}
        {aviso.equivalentes.length > 0 && (
          <Secao titulo="Mesmo remédio e mesma dose:">
            {aviso.equivalentes.map((p) => (
              <Item key={p.codigo} produto={p} lista="equivalentes" aoUsar={aoUsar} />
            ))}
          </Secao>
        )}
        {outraCaixa.length > 0 && (
          <Secao titulo="Mesmo remédio, outra quantidade na caixa:">
            {outraCaixa.map((p) => (
              <Item key={p.codigo} produto={p} lista="mesmoPrincipio" aoUsar={aoUsar} />
            ))}
          </Secao>
        )}
        {aviso.parecidos.length > 0 && (
          <Secao titulo="Parecidos com estoque:">
            {aviso.parecidos.map((p) => (
              <Item key={p.codigo} produto={p} lista="parecidos" aoUsar={aoUsar} />
            ))}
          </Secao>
        )}
        {outraDose.length > 0 && (
          <Secao titulo="Mesmo remédio, outra dose ou forma (confira a receita):">
            {outraDose.map((p) => (
              <Item key={p.codigo} produto={p} lista="mesmoPrincipio" aoUsar={aoUsar} />
            ))}
          </Secao>
        )}
        {!algumaOpcao && (
          <Text style={styles.semOpcao}>
            {!aviso.achou
              ? 'Não achei o produto pelo nome. Se der, ofereça outra marca, outro tamanho ou a encomenda.'
              : !aviso.certeza
                ? 'Não identifiquei com certeza qual é o produto. Se der, ofereça outra marca, outro tamanho ou a encomenda.'
                : 'Não há outra opção no estoque. Ofereça a encomenda ou avise o cliente quando chegar.'}
          </Text>
        )}
      </ScrollView>

      {algumaOpcao && (
        <Text style={styles.rodape}>
          Estoque do sistema{aviso.estoqueEm ? ` de ${formatDateHoraBR(aviso.estoqueEm)}` : ''} · preço de tabela, sem desconto
        </Text>
      )}
    </View>
  );
}

function Secao({ titulo, children }: { titulo: string; children: React.ReactNode }) {
  return (
    <View style={styles.secao}>
      <Text style={styles.secaoTitulo}>{titulo}</Text>
      {children}
    </View>
  );
}

function Item({
  produto: p,
  lista,
  aoUsar,
}: {
  produto: ProdutoAlternativa;
  lista?: Lista;
  aoUsar?: (frase: string, codigo: number) => void;
}) {
  const usar = lista && aoUsar && podeOferecer(p, lista);
  // "com receita" é lembrete para o balconista conferir; não tira o "Usar"
  const bloqueio = lista && !usar && p.restrita ? 'troca só com acompanhamento' : p.controlado ? 'com receita' : null;
  const lab = laboratorioLegivel(p.laboratorio);
  return (
    <View style={styles.item}>
      <Text style={styles.itemTexto} numberOfLines={2}>
        <Text style={styles.itemNome}>{nomeLegivel(p.nome)}</Text>
        {p.tipo ? (
          <Text style={[styles.tipo, styles[p.tipo]]}>{`  ${ROTULO_TIPO[p.tipo]}${lab ? ` ${lab}` : ''}`}</Text>
        ) : null}
        {` · ${p.estoque} un`}
        {p.preco != null && p.preco > 0 ? ` · ${formatBRL(p.preco)}` : ''}
        {bloqueio ? <Text style={styles.itemBloqueio}>{` · ${bloqueio}`}</Text> : null}
      </Text>
      {usar ? (
        <Pressable
          style={styles.usar}
          onPress={() => aoUsar!(fraseAlternativa(p, lista!), p.codigo)}
          accessibilityLabel={`Usar ${nomeLegivel(p.nome)} na mensagem`}
        >
          <Text style={styles.usarTexto}>Usar</Text>
        </Pressable>
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  caixa: {
    paddingHorizontal: 12,
    paddingTop: 8,
    paddingBottom: 6,
    backgroundColor: '#FFFBEB',
    borderTopWidth: 1,
    borderTopColor: '#FDE68A',
  },
  topo: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  titulo: { flex: 1, fontSize: 13, fontWeight: '700', color: '#92400E' },
  segurou: { fontSize: 12, fontWeight: '700', color: '#B91C1C', marginTop: 4 },
  origem: { fontSize: 12, color: colors.textSecondary, marginTop: 2 },
  rolagem: { maxHeight: 190, marginTop: 4 },
  rolagemConteudo: { gap: 6 },
  secao: { gap: 3 },
  secaoTitulo: { fontSize: 12, fontWeight: '600', color: colors.textPrimary },
  item: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  itemTexto: { flex: 1, fontSize: 13, color: colors.textSecondary },
  itemNome: { color: colors.textPrimary, fontWeight: '600' },
  itemBloqueio: { color: '#92400E' },
  // tipo do remédio: cor no texto (o vendedor bate o olho e acha o genérico)
  tipo: { fontSize: 12, fontWeight: '700' },
  generico: { color: '#047857' },
  similar: { color: '#1D4ED8' },
  marca: { color: colors.textSecondary },
  usar: {
    paddingHorizontal: 12,
    paddingVertical: 5,
    borderRadius: 14,
    backgroundColor: colors.navy,
  },
  usarTexto: { color: colors.white, fontSize: 12, fontWeight: '700' },
  semOpcao: { fontSize: 12, color: colors.textSecondary },
  rodape: { fontSize: 11, color: colors.textMuted, marginTop: 4 },
});
