package it.luigi.macsync

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

// Riquadro rapido "Mac": nome del Mac e batteria. Acceso se il Mac è collegato, grigio se no.
// È un riquadro "attivo": Android lo aggiorna solo quando MacBattery lo chiede (nessun controllo periodico).
// L'icona è sempre il portatile: un'icona che cambia con lo stato non sempre si aggiorna all'istante nei
// riquadri rapidi. Lo stato (a batteria, in carica, carica ferma) resta nella descrizione per TalkBack.
class MacBatteryTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        val tile = qsTile ?: return
        val info = MacBattery.current(this)

        tile.label = getSharedPreferences("MacSync_Prefs", Context.MODE_PRIVATE).getString("mac_name", null) ?: "Mac"
        tile.icon = Icon.createWithResource(this, R.drawable.ic_mac_laptop)
        if (info == null) {
            tile.subtitle = "Nessun dato"
            tile.state = Tile.STATE_INACTIVE
            tile.stateDescription = null
        } else {
            tile.subtitle = MacBattery.shortText(info)
            tile.state = if (info.isConnected) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            tile.stateDescription = MacBattery.stateLabel(info.power)
        }
        tile.updateTile()
    }

    // Il tocco apre MacSync: non accende né spegne niente
    override fun onClick() {
        super.onClick()
        val intent = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
    }
}
