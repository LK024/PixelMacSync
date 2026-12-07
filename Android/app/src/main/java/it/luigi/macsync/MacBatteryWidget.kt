package it.luigi.macsync

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews

// Widget della batteria del Mac. Un solo widget che cambia aspetto con la dimensione data nella Home:
// 1×1 come il widget Batteria di Pixel (anello + percentuale), da 2×1 in su anello + nome, percentuale e stato.
// Si aggiorna solo quando MacBattery cambia (nessun aggiornamento periodico).
class MacBatteryWidget : AppWidgetProvider() {

    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        update(context, appWidgetManager, appWidgetIds)
    }

    companion object {
        // Il launcher usa il formato più grande che ci sta. Su Pixel una cella è larga poco più di 60 dp:
        // 1×1 anello, 2×1 (circa 140 dp) anello + percentuale e stato, da 3×1 in su anche il nome del Mac.
        private val SMALL = SizeF(57f, 57f)
        private val MEDIUM = SizeF(125f, 57f)
        private val WIDE = SizeF(190f, 57f)

        fun update(context: Context, manager: AppWidgetManager, ids: IntArray) {
            val info = MacBattery.current(context)
            val macName = context.getSharedPreferences("MacSync_Prefs", Context.MODE_PRIVATE)
                .getString("mac_name", null) ?: "Mac"
            val views = RemoteViews(
                mapOf(
                    SMALL to build(context, R.layout.widget_mac_battery_small, info, macName, texts = false, name = false),
                    MEDIUM to build(context, R.layout.widget_mac_battery_medium, info, macName, texts = true, name = false),
                    WIDE to build(context, R.layout.widget_mac_battery_wide, info, macName, texts = true, name = true)
                )
            )
            manager.updateAppWidget(ids, views)
        }

        private fun build(context: Context, layout: Int, info: MacBatteryInfo?, macName: String, texts: Boolean, name: Boolean): RemoteViews {
            val views = RemoteViews(context.packageName, layout)
            val connected = info?.isConnected == true
            val level = info?.level ?: 0

            // Anello colorato da collegato, grigio da scollegato
            views.setViewVisibility(R.id.ring_on, if (connected) View.VISIBLE else View.GONE)
            views.setViewVisibility(R.id.ring_off, if (connected) View.GONE else View.VISIBLE)
            views.setProgressBar(R.id.ring_on, 100, level, false)
            views.setProgressBar(R.id.ring_off, 100, level, false)
            // Il filtro colore prevale sulla tinta del layout
            views.setInt(
                R.id.mac_icon, "setColorFilter",
                context.getColor(if (connected) R.color.widget_text else R.color.widget_text_secondary)
            )

            // Fulmine in carica, scudo con la carica ferma, niente a batteria
            val badge = when (info?.power) {
                MacPowerState.CHARGING -> R.drawable.ic_mac_badge_bolt
                MacPowerState.CHARGE_HELD -> R.drawable.ic_mac_badge_shield
                else -> null
            }
            if (badge != null) {
                views.setImageViewResource(R.id.state_badge, badge)
                views.setInt(
                    R.id.state_badge, "setColorFilter",
                    context.getColor(if (connected) R.color.widget_ring_on else R.color.widget_ring_off)
                )
                views.setViewVisibility(R.id.state_badge, View.VISIBLE)
            } else {
                views.setViewVisibility(R.id.state_badge, View.GONE)
            }

            views.setTextViewText(R.id.level, if (info == null) "—" else "$level%")
            views.setTextColor(
                R.id.level,
                context.getColor(if (connected) R.color.widget_text else R.color.widget_text_secondary)
            )

            if (name) views.setTextViewText(R.id.mac_name, macName)
            if (texts) {
                val state = when {
                    info == null -> "Nessun dato"
                    connected -> MacBattery.stateLabel(info.power)
                    else -> MacBattery.formatSince(info.disconnectedAt!!)
                }
                views.setTextViewText(R.id.state_text, state)
            }

            val description = when {
                info == null -> "$macName: nessun dato"
                connected -> "$macName: $level%, ${MacBattery.stateLabel(info.power)}"
                else -> "$macName: $level%, scollegato ${MacBattery.formatSince(info.disconnectedAt!!)}"
            }
            views.setContentDescription(android.R.id.background, description)

            // Il tocco apre MacSync
            val intent = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            views.setOnClickPendingIntent(
                android.R.id.background,
                PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
            )
            return views
        }
    }
}
