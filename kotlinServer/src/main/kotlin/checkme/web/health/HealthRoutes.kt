package checkme.web.health

import checkme.config.AppConfig
import checkme.web.health.handlers.HealthHandler
import org.http4k.core.Method
import org.http4k.routing.RoutingHttpHandler
import org.http4k.routing.bind
import org.http4k.routing.routes

fun healthRouter(config: AppConfig): RoutingHttpHandler =
    routes(
        HEALTH_SEGMENT bind Method.GET to HealthHandler(config)
    )

const val HEALTH_SEGMENT = "/health"
