// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package com.flutter.gradle

import org.gradle.api.GradleException
import org.gradle.api.artifacts.repositories.MavenArtifactRepository
import org.gradle.api.credentials.HttpHeaderCredentials
import org.gradle.authentication.http.HttpHeaderAuthentication

/** The token to download the engine with, set by the Shorebird CLI. */
object ShorebirdDownloadToken {
    private const val ENVIRONMENT_VARIABLE = "SHOREBIRD_DOWNLOAD_TOKEN"

    /**
     * Sends the token, when set, with requests to [repository], the one that
     * serves Flutter's engine. Not to a local engine's, which is a directory.
     */
    fun addTo(
        repository: MavenArtifactRepository,
        token: String? = System.getenv(ENVIRONMENT_VARIABLE)
    ) {
        if (token.isNullOrEmpty() || repository.url.scheme != "https") {
            return
        }
        if (!token.matches(Regex("[A-Za-z0-9._~+/=-]+"))) {
            throw GradleException("$ENVIRONMENT_VARIABLE is not a valid token.")
        }
        repository.credentials(HttpHeaderCredentials::class.java) {
            name = "Authorization"
            value = "Bearer $token"
        }
        repository.authentication {
            create("header", HttpHeaderAuthentication::class.java)
        }
    }
}
