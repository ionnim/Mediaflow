namespace Mediaflow.Optimizer;

// Positions here are per track kind, never FFmpeg input stream indexes. Resolve the
// positions against a fresh probe only after the inventory signature has matched.
internal sealed record TrackPlan(int[] Audio, int[] Subtitles, bool CopyVideo, string? Skip = null);
internal static class TrailerSelection
{
    internal static TrailerRules Normalize(TrailerRules? rules)
    {
        if (rules == null || rules.AudioPolicy is not ("any" or "all" or "first" or "preferred")
            || rules.SubtitlePolicy is not ("any" or "languages" or "forced" or "none")
            || rules.UnknownAudio is not ("keep" or "fallback" or "review")
            || rules.AudioMode is not ("aac" or "copy")) throw new TrailerError("Проверьте правила отбора дорожек.");
        TrailerEncoding.Validate(rules.Profile);
        static string[] Codes(string[]? raw, bool required)
        {
            if (raw is not { Length: <= 32 } || (required && raw.Length == 0) ||
                raw.Any(s => s is not { Length: 2 or 3 } || !s.All(char.IsAsciiLetter) || Analyzer.Language(s) == null))
                throw new TrailerError("Укажите известные коды языков из двух или трёх букв, например rus, eng.");
            return raw.Select(s => Analyzer.Language(s)!).Distinct().ToArray();
        }
        return rules with { AudioLanguages = Codes(rules.AudioLanguages, rules.AudioPolicy != "any"),
            SubtitleLanguages = Codes(rules.SubtitleLanguages, rules.SubtitlePolicy == "languages") };
    }

    internal static TrackPlan Choose(TrailerRules r, TrackInfo[] audio, TrackInfo[] subs, string? codec)
    {
        var kept = new SortedSet<int>();
        var unknown = Enumerable.Range(0, audio.Length).Where(i => audio[i].Language == null).ToArray();
        if (r.AudioPolicy == "any") kept.UnionWith(Enumerable.Range(0, audio.Length));
        else
        {
            if (unknown.Length != 0 && r.UnknownAudio == "review")
                return new([], [], false, "Есть звук без языка. Нужен ручной выбор.");
            foreach (var lang in r.AudioLanguages)
            {
                var candidates = Enumerable.Range(0, audio.Length)
                    .Where(i => audio[i].Language == lang)
                    .OrderBy(i => audio[i].Flags.Any(f => f is "комментарий" or "AD"))
                    .ThenByDescending(i => r.PreferDub && audio[i].Flags.Contains("дубляж")).ToArray();
                if (r.AudioPolicy == "all") kept.UnionWith(candidates);
                else if (candidates.Length != 0)
                {
                    if (audio[candidates[0]].Flags.Any(f => f is "комментарий" or "AD")) continue;
                    kept.Add(candidates[0]);
                    if (r.AudioPolicy == "preferred") break;
                }
            }
            if (r.UnknownAudio == "keep") kept.UnionWith(unknown);
            if (r.UnknownAudio == "fallback" && unknown.Length != 0 &&
                !kept.Any(i => audio[i].Language == r.AudioLanguages[0]))
                kept.Add(unknown[0]);
            if (audio.Length > 0 && !kept.Any(i => !audio[i].Flags.Any(f => f is "комментарий" or "AD")))
                return new([], [], false, "Нет подходящей основной озвучки. Нужен ручной выбор.");
            if (r.ProtectSpecial)
                kept.UnionWith(Enumerable.Range(0, audio.Length).Where(i =>
                    audio[i].Flags.Any(f => f is "AD" or "оригинал" or "lossless" or "Atmos?")));
        }
        if (r.ProtectSpecial && r.AudioMode == "aac" &&
            kept.Any(i => audio[i].Flags.Any(f => f is "lossless" or "Atmos?")))
            return new([], [], false, "Защищённый звук нельзя свести в AAC. Выберите копирование.");
        var selected = Enumerable.Range(0, subs.Length).Where(i => r.SubtitlePolicy switch
        {
            "any" => true,
            "none" => false,
            "forced" => subs[i].Flags.Contains("forced"),
            _ => (subs[i].Language is { } language ? r.SubtitleLanguages.Contains(language) : r.KeepUnknownSubs) ||
                (r.KeepForced && subs[i].Flags.Contains("forced")) ||
                (r.ProtectSpecial && subs[i].Flags.Contains("SDH"))
        }).ToArray();
        var copyVideo = r.CopyMatching && codec == r.Profile.Codec;
        bool unchanged = copyVideo && kept.Count == audio.Length && selected.Length == subs.Length &&
            (audio.Length == 0 || r.AudioMode == "copy");
        return new(kept.ToArray(), selected, copyVideo, unchanged ? "Кодек и дорожки уже подходят." : null);
    }
}
