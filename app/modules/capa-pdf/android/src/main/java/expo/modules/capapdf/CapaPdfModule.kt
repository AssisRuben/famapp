package expo.modules.capapdf

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import expo.modules.kotlin.exception.Exceptions
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import java.io.File
import java.io.FileOutputStream
import kotlin.math.roundToInt

// Capa (1ª página) do PDF escolhido no chat, como no WhatsApp. Usa o
// PdfRenderer do próprio Android: nada de biblioteca externa.
// JS: app/src/lib/capaPdf.ts
class CapaPdfModule : Module() {
  override fun definition() = ModuleDefinition {
    Name("CapaPdf")

    // Roda fora da thread da tela. Devolve { uri, largura, altura, paginas }.
    AsyncFunction("gerar") { uri: String, largura: Int ->
      val context = appContext.reactContext ?: throw Exceptions.ReactContextLost()
      val pasta = context.cacheDir
      // capas de PDFs anteriores não se acumulam
      pasta.listFiles { f -> f.name.startsWith("capa-pdf-") }?.forEach { it.delete() }

      val descritor = context.contentResolver.openFileDescriptor(Uri.parse(uri), "r")
        ?: throw IllegalArgumentException("Não foi possível abrir o PDF.")
      descritor.use { fd ->
        PdfRenderer(fd).use { renderer ->
          renderer.openPage(0).use { pagina ->
            val largo = largura.coerceIn(200, 1600)
            val alto = (pagina.height.toFloat() * largo / pagina.width).roundToInt().coerceIn(1, largo * 4)
            val imagem = Bitmap.createBitmap(largo, alto, Bitmap.Config.ARGB_8888)
            imagem.eraseColor(Color.WHITE)
            pagina.render(imagem, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            val arquivo = File(pasta, "capa-pdf-${System.currentTimeMillis()}.jpg")
            FileOutputStream(arquivo).use { imagem.compress(Bitmap.CompressFormat.JPEG, 85, it) }
            imagem.recycle()
            mapOf(
              "uri" to Uri.fromFile(arquivo).toString(),
              "largura" to largo,
              "altura" to alto,
              "paginas" to renderer.pageCount
            )
          }
        }
      }
    }
  }
}
