package it.luigi.macsync

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.service.quicksettings.TileService
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter

// Come il Mac è alimentato in quel momento (comando MAC_BATTERY dal Mac)
enum class MacPowerState(val code: Int) {
    ON_BATTERY(0),
    CHARGING(1),       // in carica, o attaccato e carico al 100%: fulmine
    CHARGE_HELD(2);    // attaccato ma macOS tiene ferma la carica: scudo

    companion object {
        // Uno stato sconosciuto (versioni future del Mac) vale come "a batteria"
        fun fromCode(code: Int?): MacPowerState = entries.firstOrNull { it.code == code } ?: ON_BATTERY
    }
}

// Ultima batteria nota del Mac. disconnectedAt è l'ora in cui il collegamento si è chiuso
// (null mentre il Mac è collegato): fino a quel momento il valore era aggiornato.
data class MacBatteryInfo(val level: Int, val power: MacPowerState, val disconnectedAt: Long?) {
    val isConnected get() = disconnectedAt == null
}

object MacBattery {

    private const val KEY_LEVEL = "mac_battery_level"
    private const val KEY_STATE = "mac_battery_state"
    private const val KEY_DISCONNECTED_AT = "mac_battery_disconnected_at"
    private const val KEY_LAST_UPDATE = "mac_battery_last_update"

    private val _info = MutableStateFlow<MacBatteryInfo?>(null)
    val info: StateFlow<MacBatteryInfo?> = _info

    @Volatile
    private var loaded = false

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences("MacSync_Prefs", Context.MODE_PRIVATE)

    // Valore salvato, letto una volta per processo. Se il processo è stato chiuso mentre il Mac era collegato,
    // non sappiamo quando si è scollegato: vale l'ora dell'ultimo aggiornamento ricevuto.
    fun current(context: Context): MacBatteryInfo? {
        if (!loaded) {
            synchronized(this) {
                if (!loaded) {
                    val prefs = prefs(context)
                    if (prefs.contains(KEY_LEVEL)) {
                        val disconnectedAt = prefs.getLong(KEY_DISCONNECTED_AT, 0L).takeIf { it > 0 }
                            ?: prefs.getLong(KEY_LAST_UPDATE, System.currentTimeMillis())
                        _info.value = MacBatteryInfo(
                            level = prefs.getInt(KEY_LEVEL, 0),
                            power = MacPowerState.fromCode(prefs.getInt(KEY_STATE, 0)),
                            disconnectedAt = disconnectedAt
                        )
                    }
                    loaded = true
                }
            }
        }
        return _info.value
    }

    // MAC_BATTERY␟percentuale␟stato, arrivato dal Mac collegato
    fun onUpdate(context: Context, level: Int, stateCode: Int?) {
        current(context)
        val info = MacBatteryInfo(level.coerceIn(0, 100), MacPowerState.fromCode(stateCode), disconnectedAt = null)
        val now = System.currentTimeMillis()
        prefs(context).edit()
            .putInt(KEY_LEVEL, info.level)
            .putInt(KEY_STATE, info.power.code)
            .remove(KEY_DISCONNECTED_AT)
            .putLong(KEY_LAST_UPDATE, now)
            .apply()
        publish(context, info)
    }

    // Il Mac si è scollegato: resta l'ultimo valore, con l'ora della disconnessione
    fun onDisconnected(context: Context) {
        val last = current(context) ?: return
        if (!last.isConnected) return
        val now = System.currentTimeMillis()
        prefs(context).edit().putLong(KEY_DISCONNECTED_AT, now).apply()
        publish(context, last.copy(disconnectedAt = now))
    }

    private fun publish(context: Context, info: MacBatteryInfo) {
        if (_info.value == info) return
        _info.value = info
        refreshSurfaces(context)
    }

    // Riquadro rapido e widget si aggiornano solo quando cambia qualcosa
    fun refreshSurfaces(context: Context) {
        val app = context.applicationContext
        runCatching { TileService.requestListeningState(app, ComponentName(app, MacBatteryTileService::class.java)) }
        val manager = AppWidgetManager.getInstance(app)
        val ids = manager.getAppWidgetIds(ComponentName(app, MacBatteryWidget::class.java))
        if (ids.isNotEmpty()) MacBatteryWidget.update(app, manager, ids)
    }

    // "alle 18:40", "ieri alle 18:40", "il 12/11 alle 18:40"
    fun formatSince(timestamp: Long): String {
        val zone = ZoneId.systemDefault()
        val moment = Instant.ofEpochMilli(timestamp).atZone(zone)
        val time = moment.format(DateTimeFormatter.ofPattern("HH:mm"))
        val today = LocalDate.now(zone)
        return when (moment.toLocalDate()) {
            today -> "alle $time"
            today.minusDays(1) -> "ieri alle $time"
            else -> "il ${moment.format(DateTimeFormatter.ofPattern("dd/MM"))} alle $time"
        }
    }

    // Testo breve: "64%" da collegato, "64% · alle 18:40" da scollegato
    fun shortText(info: MacBatteryInfo): String =
        if (info.isConnected) "${info.level}%" else "${info.level}% · ${formatSince(info.disconnectedAt!!)}"

    fun stateIcon(power: MacPowerState): Int = when (power) {
        MacPowerState.ON_BATTERY -> R.drawable.ic_mac_battery
        MacPowerState.CHARGING -> R.drawable.ic_mac_battery_charging
        MacPowerState.CHARGE_HELD -> R.drawable.ic_mac_battery_held
    }

    fun stateLabel(power: MacPowerState): String = when (power) {
        MacPowerState.ON_BATTERY -> "A batteria"
        MacPowerState.CHARGING -> "In carica"
        MacPowerState.CHARGE_HELD -> "Carica ferma"
    }
}
