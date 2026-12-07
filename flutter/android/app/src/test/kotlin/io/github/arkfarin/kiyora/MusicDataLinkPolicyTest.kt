package io.github.arkfarin.kiyora

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MusicDataLinkPolicyTest {
    @Test fun acceptsPublicAttributionAndLicensePages() {
        val uuid = "12345678-1234-4234-8234-123456789abc"
        assertTrue(MusicDataLinkPolicy.allowed("https://musicbrainz.org/recording/$uuid"))
        assertTrue(MusicDataLinkPolicy.allowed("https://musicbrainz.org/artist/$uuid"))
        assertTrue(MusicDataLinkPolicy.allowed("https://musicbrainz.org/release/$uuid/cover-art"))
        assertTrue(MusicDataLinkPolicy.allowed("https://www.wikidata.org/wiki/Q42"))
        assertTrue(MusicDataLinkPolicy.allowed("https://commons.wikimedia.org/wiki/File:Portrait.jpg"))
        assertTrue(MusicDataLinkPolicy.allowed("https://creativecommons.org/licenses/by-sa/4.0/"))
        assertTrue(MusicDataLinkPolicy.allowed("https://creativecommons.org/publicdomain/zero/1.0/"))
    }

    @Test fun rejectsPrivateArbitraryAndSpoofedTargets() {
        val invalid = listOf(
            null, "", "http://musicbrainz.org/artist/12345678-1234-4234-8234-123456789abc",
            "https://musicbrainz.org.evil.invalid/recording/12345678-1234-4234-8234-123456789abc",
            "https://user@musicbrainz.org/recording/12345678-1234-4234-8234-123456789abc",
            "https://musicbrainz.org:443/recording/12345678-1234-4234-8234-123456789abc",
            "https://www.wikidata.org/wiki/Q42?redirect=https://evil.invalid",
            "https://commons.wikimedia.org/wiki/File:..%2fSecrets.jpg",
            "https://creativecommons.org/licenses/by-sa/4.0/#tracking",
            "https://github.com/Arkfarin/kiyora/releases",
            "file:///sdcard/Music/album.png",
            "https://www.wikidata.org/wiki/../../private",
        )
        invalid.forEach { assertFalse("accepted: $it", MusicDataLinkPolicy.allowed(it)) }
    }
}
