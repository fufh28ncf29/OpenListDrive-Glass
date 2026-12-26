using OpenListDrive.Core.Media;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class BetterLyricsParserTests
{
    [Fact]
    public void ParseYrc_ExtractsSyllablesTranslationAndKaraokeProgress()
    {
        var yrc = "[12000,2500](12000,500,0)星辰(12500,1000,0)大海(13500,1000,0)永恒\n";
        var tr = "[00:12.10]Stars and sea forever\n";
        var lines = BetterLyricsParser.ParseAny(yrc, tr);

        Assert.Single(lines);
        Assert.Equal("星辰大海永恒", lines[0].Text);
        Assert.Equal("Stars and sea forever", lines[0].Translation);
        Assert.True(lines[0].HasKaraoke);
        Assert.Equal(3, lines[0].Syllables.Count);
        Assert.Equal(0, lines[0].GetHighlightedCharCount(11900));
        Assert.Equal(2, lines[0].GetHighlightedCharCount(12500));
        Assert.Equal(4, lines[0].GetHighlightedCharCount(13500));
        Assert.Equal(6, lines[0].GetHighlightedCharCount(14500));
    }

    [Fact]
    public void ParseEnhancedLrcAndTtml_ExtractsWordTimings()
    {
        var elrc = "[00:05.00]<00:05.00>Hello <00:05.50>world\n";
        var el = BetterLyricsParser.ParseAny(elrc);
        Assert.Single(el);
        Assert.True(el[0].HasKaraoke);
        Assert.Equal(2, el[0].Syllables.Count);

        var ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p begin="00:10.000" end="00:12.500">
              <span begin="00:10.000" end="00:11.000">Moon</span><span begin="00:11.000" end="00:12.500">light</span>
              <span ttm:role="x-translation">月光</span>
            </p>
          </div></body>
        </tt>
        """;
        var tl = BetterLyricsParser.ParseAny(ttml);
        Assert.Single(tl);
        Assert.Equal("Moonlight", tl[0].Text);
        Assert.Equal("月光", tl[0].Translation);
        Assert.Equal(2, tl[0].Syllables.Count);
    }
}
