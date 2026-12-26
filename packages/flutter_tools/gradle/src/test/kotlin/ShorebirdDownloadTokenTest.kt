// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package com.flutter.gradle

import org.gradle.api.GradleException
import org.gradle.api.artifacts.repositories.MavenArtifactRepository
import org.gradle.api.credentials.HttpHeaderCredentials
import org.gradle.authentication.Authentication
import org.gradle.authentication.http.HttpHeaderAuthentication
import org.gradle.testfixtures.ProjectBuilder
import java.net.URI
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue

class ShorebirdDownloadTokenTest {
    private fun repository(
        url: String,
        token: String?
    ): MavenArtifactRepository =
        ProjectBuilder.builder().build().repositories.maven {
            this.url = URI(url)
            ShorebirdDownloadToken.addTo(this, token)
        }

    private fun authentications(repository: MavenArtifactRepository): List<Authentication> {
        val result = mutableListOf<Authentication>()
        repository.authentication { result.addAll(this) }
        return result
    }

    @Test
    fun `sends the token as a bearer header`() {
        val repository = repository("https://download.shorebird.dev/download.flutter.io", "secret")
        val credentials = repository.getCredentials(HttpHeaderCredentials::class.java)
        assertEquals("Authorization", credentials.name)
        assertEquals("Bearer secret", credentials.value)
        assertIs<HttpHeaderAuthentication>(authentications(repository).single())
    }

    @Test
    fun `refuses an invalid token without printing it`() {
        val error =
            assertFailsWith<GradleException> {
                repository("https://download.shorebird.dev/download.flutter.io", "secret\n")
            }
        assertFalse(error.stackTraceToString().contains("secret"))
    }

    @Test
    fun `sends nothing without a token, or to a local engine or plain http`() {
        for ((url, token) in listOf(
            "https://download.shorebird.dev/download.flutter.io" to null,
            "https://download.shorebird.dev/download.flutter.io" to "",
            "file:///engine/repo" to "secret",
            "http://download.shorebird.dev/download.flutter.io" to "secret"
        )) {
            assertTrue(authentications(repository(url, token)).isEmpty(), url)
        }
    }
}
