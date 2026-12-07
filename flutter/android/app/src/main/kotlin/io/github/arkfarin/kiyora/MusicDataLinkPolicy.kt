package io.github.arkfarin.kiyora

import java.net.URI

/** User-initiated public attribution links. Never open a URL synthesized
 * from private vault identifiers or allow an arbitrary redirect target. */
internal object MusicDataLinkPolicy {
    private val mbRecord = Regex("/(artist|recording|release)/[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}(/cover-art)?")
    private val wikidataItem = Regex("/wiki/Q[1-9][0-9]{0,11}")
    private val commonsFile = Regex("/wiki/File:[A-Za-z0-9_.%():-]{1,200}")
    private val ccLicense = Regex("/(licenses/[a-z-]+|publicdomain/(zero|mark))/[0-9]{1,2}\\.[0-9]{1,2}/?")

    fun allowed(url: String?): Boolean {
        if (url == null || url.length !in 1..512) return false
        val uri = try { URI(url) } catch (_: Exception) { return false }
        val host = uri.host ?: return false
        if (uri.scheme != "https" || uri.rawAuthority != host ||
            uri.rawUserInfo != null || uri.port != -1 ||
            uri.rawQuery != null || uri.rawFragment != null || uri.isOpaque) {
            return false
        }
        val path = uri.rawPath ?: return false
        // Disallow encoded path separators and control characters even when
        // the destination web server would decode them differently.
        if (Regex("%2[fF]|%5[cC]|%0[0-9a-fA-F]|%1[0-9a-fA-F]").containsMatchIn(path)) {
            return false
        }
        return when (host) {
            "musicbrainz.org" -> mbRecord.matches(path)
            "www.wikidata.org" -> wikidataItem.matches(path)
            "commons.wikimedia.org" -> commonsFile.matches(path) && !path.contains("..")
            "creativecommons.org", "www.creativecommons.org" -> ccLicense.matches(path)
            else -> false
        }
    }
}
