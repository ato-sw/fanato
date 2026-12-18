import Foundation
import Testing
@testable import AtoUpdates

@Test func versionOrderIsNumeric() throws {
    let patch = try #require(ReleaseVersion(tag: "v1.9.10"))
    let minor = try #require(ReleaseVersion("1.10.0"))
    let major = try #require(ReleaseVersion("2.0.0"))
    #expect(patch < minor)
    #expect(minor < major)
    #expect(patch.version == "1.9.10")
    #expect(ReleaseVersion(patch.version) == patch)
    #expect(ReleaseVersion(tag: "v0.0.0") != nil)
}

@Test(arguments: ["1.2.3", "vv1.2.3", "v1.2", "v1.02.0", "v1.2.3-beta", "v1.2.3+4", "v1.2.3\n",
                  "v+1.2.3", "v1.-1.0", "v1.2.٣", "v1..3", "v1.2.3/..", "v9999999999999999999999.0.0"])
func rejectsInvalidReleaseTag(_ tag: String) {
    #expect(ReleaseVersion(tag: tag) == nil)
}

private let source = GitHubReleases(owner: "ato-sw", repository: "fanato")

@Test func githubOnlyUsesFixedRepositoryAndValidatedTag() throws {
    let request = source.request
    #expect(request.url?.absoluteString == "https://api.github.com/repos/ato-sw/fanato/releases/latest")
    #expect(request.httpMethod == "GET")
    #expect(request.httpBody == nil)
    let data = Data("""
        {"tag_name":"v1.2.3", "draft":false, "prerelease":false, "html_url":"https://invalid.example/",
         "assets":[{"name":"appcast.xml", "browser_download_url":"https://invalid.example/appcast.xml"}]}
        """.utf8)
    let release = try source.parse(data, status: 200)
    #expect(release.releaseURL.absoluteString == "https://github.com/ato-sw/fanato/releases/tag/v1.2.3")
    #expect(release.appcastURL?.absoluteString == "https://github.com/ato-sw/fanato/releases/download/v1.2.3/appcast.xml")
    let manual = try source.parse(Data("""
        {"tag_name":"v1.2.3", "draft":false, "prerelease":false, "assets":[{"name":"other.xml"}]}
        """.utf8), status: 200)
    #expect(manual.appcastURL == nil)
    #expect(manual.releaseURL == release.releaseURL)
}

@Test(arguments: [
    #"{"tag_name":"v2.0.0","draft":true,"prerelease":false}"#,
    #"{"tag_name":"v2.0.0","draft":false,"prerelease":true}"#,
    #"{"tag_name":"v2.0.0","prerelease":false}"#,
    #"{"tag_name":"v2.0.0-beta","draft":false,"prerelease":false}"#,
    "not JSON"
])
func malformedOrUnpublishedReleaseIsNeverOffered(_ payload: String) {
    #expect(throws: ReleaseError.invalid) { try source.parse(Data(payload.utf8), status: 200) }
}

@Test func githubErrors() {
    #expect(throws: ReleaseError.rateLimited) { try source.parse(Data(), status: 403, limited: true) }
    #expect(throws: ReleaseError.rateLimited) { try source.parse(Data(), status: 429) }
    for status in [301, 403, 404, 500] {
        #expect(throws: ReleaseError.invalid) { try source.parse(Data(), status: status) }
    }
}
