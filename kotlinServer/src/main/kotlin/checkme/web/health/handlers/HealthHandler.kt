package checkme.web.health.handlers

import checkme.config.AppConfig
import org.http4k.core.HttpHandler
import org.http4k.core.Request
import org.http4k.core.Response
import org.http4k.core.Status
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket

private const val SOCKET_CONNECT_TIMEOUT_MS = 2000

class HealthHandler(
    private val config: AppConfig,
) : HttpHandler {
    override fun invoke(request: Request): Response =
        if (
            isTcpReachable(config.databaseConfig.host, config.databaseConfig.port) &&
            isTcpReachable(config.checkDatabaseConfig.host, config.checkDatabaseConfig.port)
        ) {
            Response(Status.OK).body("ok")
        } else {
            Response(Status.SERVICE_UNAVAILABLE).body("unavailable")
        }

    private fun isTcpReachable(
        host: String,
        port: Int,
    ): Boolean {
        val targetHost = if (host == "localhost") "127.0.0.1" else host
        return try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress(targetHost, port), SOCKET_CONNECT_TIMEOUT_MS)
            }
            true
        } catch (_: IOException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        }
    }
}
