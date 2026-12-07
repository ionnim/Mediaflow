namespace Mediaflow.Plugin.Statistics;

internal static class StorageProjection
{
    internal static object From(List<Dictionary<string, object?>> days)
    {
        var completeSizes = days.Where(d => !Convert.ToBoolean(d["capped"]) && Equals(d["knownSizes"], d["versions"])
            && Convert.ToInt64(d["itemsWithoutSources"]) == 0 && d["knownBytes"] != null);
        // Keep only the contiguous tail. Gaps, missing sizes and a newly selected volume invalidate the older baseline.
        var catalog = Tail(days, completeSizes.Select(d => Convert.ToInt64(d["capturedUtcMs"])).ToHashSet());
        var latest = days.LastOrDefault();
        var volume = days.Where(d => latest?["volume"] != null && Equals(d["volume"], latest["volume"])
            && Equals(d["capacityBytes"], latest["capacityBytes"]) && d["availableBytes"] != null);
        var available = Tail(days, volume.Select(d => Convert.ToInt64(d["capturedUtcMs"])).ToHashSet());
        return new { horizonDays = 7, method = "dailyLinearPrediction95-v1",
            knownCatalogBytes = Estimate(catalog, "knownBytes", null),
            availableVolumeBytes = Estimate(available, "availableBytes", latest?["capacityBytes"] as long?) };
    }

    private static List<Dictionary<string, object?>> Tail(List<Dictionary<string, object?>> all, HashSet<long> eligible)
    {
        var consecutive = new List<Dictionary<string, object?>>();
        long? previous = null;
        for (int i = all.Count - 1; i >= 0; i--)
        {
            long t = Convert.ToInt64(all[i]["capturedUtcMs"]);
            if (!eligible.Contains(t) || (previous.HasValue && previous.Value - t > 2.5 * LibraryAnalyticsController.Day)) break;
            consecutive.Add(all[i]);
            previous = t;
        }
        consecutive.Reverse();
        return consecutive;
    }

    private static object Estimate(List<Dictionary<string, object?>> rows, string field, long? capacity)
    {
        int n = rows.Count;
        if (n < 7) return new { status = "insufficientDailySamples", samples = n };
        long first = Convert.ToInt64(rows[0]["capturedUtcMs"]);
        double[] x = rows.Select(r => (Convert.ToInt64(r["capturedUtcMs"]) - first) / (double)LibraryAnalyticsController.Day).ToArray();
        double[] y = rows.Select(r => Convert.ToDouble(r[field])).ToArray();
        double mx = x.Average(), my = y.Average(), sumSquares = x.Sum(v => (v - mx) * (v - mx));
        double slope = x.Zip(y, (a, b) => (a - mx) * (b - my)).Sum() / sumSquares;
        double intercept = my - slope * mx;
        double error = Math.Sqrt(x.Zip(y, (a, b) => Math.Pow(b - (intercept + slope * a), 2)).Sum() / (n - 2));
        double future = x[^1] + 7, prediction = intercept + slope * future;
        // Two-sided Student t for 5 df (n>=7); conservative when n grows. A prediction interval includes residual noise.
        double margin = 2.571 * error * Math.Sqrt(1.0 + 1.0 / n + Math.Pow(future - mx, 2) / sumSquares);
        double Bound(double value) => Math.Round(Math.Clamp(value, 0, (double)(capacity ?? long.MaxValue)));
        return new { status = "available", samples = n, sourceFromUtcMs = first, sourceUntilUtcMs = rows[^1]["capturedUtcMs"],
            slopeBytesPerDay = slope, historicalResidualBytes = error, estimateBytes = Bound(prediction),
            lowerBytes = Bound(prediction - margin), upperBytes = Bound(prediction + margin) };
    }
}
