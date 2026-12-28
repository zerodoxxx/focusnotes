using System.Text;
using CaptureApp.Updates;
using Xunit;

namespace CaptureApp.Updates.Tests;

public sealed class IndexSignatureTests
{
    private const string Channel = "win-x64";
    private static readonly byte[] Index = Encoding.UTF8.GetBytes("{\"Assets\":[{\"PackageId\":\"x\"}]}");

    private static (byte[] Seed, byte[] PublicKey, string Entry, string Id) NewKey()
    {
        var (seed, publicKey) = IndexSignature.GenerateKeyPair();
        var id = IndexSignature.KeyIdFor(publicKey);
        return (seed, publicKey, $"{id}:{Convert.ToBase64String(publicKey)}", id);
    }

    private static IndexRejection Rejection(Action action) =>
        Assert.Throws<IndexVerificationException>(action).Reason;

    [Fact]
    public void SignaturesRoundTripAcrossKeyRotationAndRejectTampering()
    {
        var first = NewKey();
        var second = NewKey();
        var signature = IndexSignature.Sign(Index, Channel, first.Id, first.Seed);
        var firstOnly = TrustedKeys.Parse(first.Entry);
        IndexSignature.Verify(Index, signature, Channel, firstOnly);
        using var json = System.Text.Json.JsonDocument.Parse(signature);
        Assert.Equal(1, json.RootElement.GetProperty("format").GetInt32());
        Assert.Equal(first.Id, json.RootElement.GetProperty("keyId").GetString());
        Assert.Equal(Channel, json.RootElement.GetProperty("channel").GetString());
        Assert.Equal(64, Convert.FromBase64String(json.RootElement.GetProperty("signature").GetString()!).Length);

        var both = TrustedKeys.Parse($"{first.Entry},{second.Entry}");
        var secondSignature = IndexSignature.Sign(Index, Channel, second.Id, second.Seed);
        IndexSignature.Verify(Index, signature, Channel, both);
        IndexSignature.Verify(Index, secondSignature, Channel, both);
        Assert.Equal(IndexRejection.UnknownKey, Rejection(() => IndexSignature.Verify(Index, signature, Channel, TrustedKeys.Parse(second.Entry))));

        var tampered = (byte[])Index.Clone();
        tampered[5] ^= 1;
        Assert.Equal(IndexRejection.InvalidSignature, Rejection(() => IndexSignature.Verify(tampered, signature, Channel, firstOnly)));
        Assert.Equal(IndexRejection.UnknownKey, Rejection(() => IndexSignature.Verify(Index, secondSignature, Channel, firstOnly)));
        var impersonated = IndexSignature.Sign(Index, Channel, first.Id, second.Seed);
        Assert.Equal(IndexRejection.InvalidSignature, Rejection(() => IndexSignature.Verify(Index, impersonated, Channel, firstOnly)));
        var differentChannel = IndexSignature.Sign(Index, "win-arm64", first.Id, first.Seed);
        Assert.Equal(IndexRejection.ChannelMismatch, Rejection(() => IndexSignature.Verify(Index, differentChannel, Channel, firstOnly)));
        var relabelled = differentChannel.Replace("win-arm64", Channel, StringComparison.Ordinal);
        Assert.Equal(IndexRejection.InvalidSignature, Rejection(() => IndexSignature.Verify(Index, relabelled, Channel, firstOnly)));
    }

    [Fact]
    public void BadSignatureFilesAreRefused()
    {
        (string? Signature, IndexRejection Expected)[] cases =
        [
            (null, IndexRejection.MissingSignature),
            ("", IndexRejection.MissingSignature),
            ("not json", IndexRejection.MalformedSignature),
            ("{\"format\":1,\"keyId\":\"a\",\"channel\":\"win-x64\",\"signature\":\"!!\"}", IndexRejection.MalformedSignature),
            ("{\"format\":2,\"keyId\":\"a\",\"channel\":\"win-x64\",\"signature\":\"AAAA\"}", IndexRejection.UnsupportedFormat)
        ];
        var key = NewKey();
        var trusted = TrustedKeys.Parse(key.Entry);
        Assert.All(cases, item =>
            Assert.Equal(item.Expected, Rejection(() => IndexSignature.Verify(Index, item.Signature, Channel, trusted))));
    }

    [Fact]
    public void EmptyAndDuplicateKeySetsAreHandled()
    {
        Assert.True(TrustedKeys.Parse("").IsEmpty);
        Assert.True(TrustedKeys.Parse("  ").IsEmpty);
        Assert.True(TrustedKeys.Parse(null).IsEmpty);
        var first = NewKey();
        var second = NewKey();
        Assert.Equal(IndexRejection.UnknownKey, Rejection(() => IndexSignature.Verify(Index, IndexSignature.Sign(Index, Channel, first.Id, first.Seed), Channel, TrustedKeys.Empty)));
        Assert.Throws<FormatException>(() => TrustedKeys.Parse($"{first.Entry},{first.Id}:{Convert.ToBase64String(second.PublicKey)}"));
    }

    [Fact]
    public void MalformedKeyListsThrow()
    {
        string[] lists =
        [
            "nocolon",
            "id:***",
            "id:AAAA",
            "a:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=;b:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "a:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\nb:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        ];
        Assert.All(lists, list => Assert.Throws<FormatException>(() => TrustedKeys.Parse(list)));
    }

    [Fact]
    public void CommittedKeyListParses()
    {
        var keys = TrustedKeys.Parse("kbf4ab7d4:rIE1XtVJiExoWRe9BDxQ7kLgyyrRER5FJIBnkWFK4Vk=,k86ab515c:ShR8AP9gQs0IWwYUGHei0R1KkDq7MUdUb2igadx5P2U=");
        Assert.True(keys.TryGet("kbf4ab7d4", out _));
        Assert.True(keys.TryGet("k86ab515c", out _));
    }
}
