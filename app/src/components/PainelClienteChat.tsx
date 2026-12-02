import React, { useEffect, useState } from 'react';
import { ActivityIndicator, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import { useAuth } from '../context/AuthContext';
import { repository } from '../data';
import { colors } from '../theme/colors';
import { formatBRL, formatDateBR, nomeCurto, todayISO } from '../lib/format';
import { proximasCompras } from '../lib/recompra';
import { HistoricoCompraCliente, PainelClienteChat } from '../types/domain';
import { ProximasCompras } from './ProximasCompras';

interface Props {
  codigoCliente: number | null;
  nomeCliente: string | null;
  aoTrocarCadastro: () => void;
}

// Painel do cliente no chat (02/12/2026): ao lado da conversa no PC do
// balcão, ficha por cima da conversa no celular. Abrir a conversa já fica
// registrado em chat_acessos; o painel não registra de novo.
export function PainelCliente({ codigoCliente, nomeCliente, aoTrocarCadastro }: Props) {
  const { profile } = useAuth();
  const [dados, setDados] = useState<PainelClienteChat | null>(null);
  const [erro, setErro] = useState<string | null>(null);
  const [recarga, setRecarga] = useState(0);

  useEffect(() => {
    if (!profile || codigoCliente == null) return;
    let vivo = true;
    setDados(null);
    setErro(null);
    repository
      .getPainelClienteChat(profile, codigoCliente)
      .then((d) => vivo && setDados(d))
      .catch((e) => vivo && setErro(e instanceof Error ? e.message : 'Tente novamente.'));
    return () => {
      vivo = false;
    };
  }, [profile?.id, codigoCliente, recarga]);

  if (codigoCliente == null) {
    return (
      <View style={styles.painel}>
        <Text style={styles.detalhe}>
          Esta conversa não está vinculada a um cadastro. Vincule para ver as compras do cliente.
        </Text>
        <Pressable style={styles.botao} onPress={aoTrocarCadastro}>
          <Text style={styles.botaoTexto}>Vincular ao cadastro</Text>
        </Pressable>
      </View>
    );
  }

  return (
    <ScrollView style={styles.flex} contentContainerStyle={styles.painel}>
      <Text style={styles.nome}>{nomeCliente ?? `Cliente ${codigoCliente}`}</Text>
      <View style={styles.linha}>
        <Text style={styles.detalhe}>Cód. {codigoCliente}</Text>
        <Pressable onPress={aoTrocarCadastro} hitSlop={6}>
          <Text style={styles.link}>Trocar cadastro</Text>
        </Pressable>
        <Pressable onPress={() => setRecarga((r) => r + 1)} hitSlop={6}>
          <Text style={styles.link}>Atualizar</Text>
        </Pressable>
      </View>

      {erro ? (
        <View style={styles.bloco}>
          <Text style={styles.erro}>Não foi possível carregar: {erro}</Text>
          <Pressable onPress={() => setRecarga((r) => r + 1)} hitSlop={6}>
            <Text style={styles.link}>Tentar de novo</Text>
          </Pressable>
        </View>
      ) : !dados ? (
        <ActivityIndicator style={styles.espera} />
      ) : (
        <>
          <Resumo dados={dados} />
          <View style={styles.bloco}>
            <ProximasCompras recompras={proximasCompras(dados.recorrentes, codigoCliente)} sugestoes={dados.sugestoes} />
          </View>
          <UltimasCompras itens={dados.historico} />
        </>
      )}
    </ScrollView>
  );
}

function diasAtras(data: string): string {
  const dias = Math.round((Date.parse(todayISO()) - Date.parse(data)) / 86400000);
  if (dias <= 0) return 'hoje';
  if (dias === 1) return 'ontem';
  return `há ${dias} dias`;
}

function Resumo({ dados }: { dados: PainelClienteChat }) {
  const linhas: [string, string][] = [
    [
      'Última compra',
      dados.ultimaCompra ? `${diasAtras(dados.ultimaCompra)} (${formatDateBR(dados.ultimaCompra)})` : 'nenhuma com cadastro',
    ],
    [
      'Últimos 6 meses',
      dados.compras6Meses > 0
        ? `${formatBRL(dados.valor6Meses)} em ${dados.compras6Meses} compra${dados.compras6Meses > 1 ? 's' : ''}`
        : 'nenhuma compra',
    ],
    ['Este mês', dados.valorMesAtual > 0 ? formatBRL(dados.valorMesAtual) : 'ainda não comprou'],
  ];
  if (dados.vendedoresCarteira.length > 0) {
    linhas.push(['Carteira de', dados.vendedoresCarteira.map(nomeCurto).join(', ')]);
  }
  return (
    <View style={styles.bloco}>
      {linhas.map(([rotulo, valor]) => (
        <View key={rotulo} style={styles.linhaResumo}>
          <Text style={styles.rotulo}>{rotulo}</Text>
          <Text style={styles.valor}>{valor}</Text>
        </View>
      ))}
    </View>
  );
}

// Itens agrupados por venda: data e vendedor uma vez, produtos embaixo.
function UltimasCompras({ itens }: { itens: HistoricoCompraCliente[] }) {
  const vendas: { id: number; itens: HistoricoCompraCliente[] }[] = [];
  for (const i of itens) {
    const ultima = vendas[vendas.length - 1];
    if (ultima && ultima.id === i.vendaId) ultima.itens.push(i);
    else vendas.push({ id: i.vendaId, itens: [i] });
  }
  return (
    <View style={styles.bloco}>
      <Text style={styles.titulo}>Últimas compras</Text>
      {vendas.length === 0 && <Text style={styles.detalhe}>Nenhuma compra registrada.</Text>}
      {vendas.map((v) => (
        <View key={v.id} style={styles.venda}>
          <Text style={styles.vendaCabecalho}>
            {formatDateBR(v.itens[0].dataEmissao)}
            {v.itens[0].nomeVendedor ? ` · ${nomeCurto(v.itens[0].nomeVendedor)}` : ''}
          </Text>
          {v.itens.map((i) => (
            <View key={i.itemId} style={styles.linha}>
              <Text style={styles.produto} numberOfLines={1}>
                {i.nomeProduto}
              </Text>
              <Text style={styles.detalhe}>
                {i.quantidade}x · {formatBRL(i.valorTotal)}
              </Text>
            </View>
          ))}
        </View>
      ))}
    </View>
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
  painel: { padding: 14, gap: 6 },
  nome: { fontSize: 15, fontWeight: '700', color: colors.textPrimary },
  linha: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  detalhe: { fontSize: 12, color: colors.textSecondary },
  link: { fontSize: 12, fontWeight: '700', color: colors.navy },
  espera: { marginTop: 24 },
  erro: { fontSize: 12, color: '#991B1B' },
  bloco: { marginTop: 10, gap: 4 },
  titulo: { fontSize: 13, fontWeight: '600', color: colors.textPrimary, marginBottom: 2 },
  linhaResumo: { flexDirection: 'row', justifyContent: 'space-between', gap: 10 },
  rotulo: { fontSize: 12, color: colors.textSecondary },
  valor: { flexShrink: 1, textAlign: 'right', fontSize: 12, fontWeight: '600', color: colors.textPrimary },
  venda: {
    paddingVertical: 6,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderBottomColor: colors.border,
  },
  vendaCabecalho: { fontSize: 11, fontWeight: '700', color: colors.textSecondary, marginBottom: 2 },
  produto: { flex: 1, fontSize: 12, color: colors.textPrimary },
  botao: {
    alignSelf: 'flex-start',
    borderWidth: 1,
    borderColor: colors.navy,
    borderRadius: 8,
    paddingHorizontal: 10,
    paddingVertical: 6,
    marginTop: 6,
  },
  botaoTexto: { color: colors.navy, fontWeight: '700', fontSize: 12 },
});
