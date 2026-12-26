using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;

// ============================================================
// Pure Zero-Dependency C# DouZero WP (ICML 2021) Neural Engine
// - Clockwise Endfield Table: Me(0) -> Left(2) -> Right(1) -> Me(0)
//   * Landlord=0 (Me)    -> Landlord (Up=Right[1], Down=Left[2])
//   * Landlord=1 (Right) -> LandlordDown (Me acts immediately after Right)
//   * Landlord=2 (Left)  -> LandlordUp   (Me acts immediately before Left)
// - Exact Deterministic Endgame Guard (0.0% forced loss / 100.0% forced win)
// - Runs LSTM ONCE per turn + parallelized sparse MLP (~3-8 ms!)
// ============================================================

public enum DzRole {
    Landlord = 0,
    LandlordDown = 1, // Plays immediately AFTER Landlord
    LandlordUp = 2    // Plays immediately BEFORE Landlord
}

public class DouZeroPureNet {
    public int XDim;
    private float[] _lstmW; // [512, 162] (i, o, f, c each 128 x 162)
    private float[] _lstmR; // [512, 128] (i, o, f, c each 128 x 128)
    private float[] _lstmB; // [1024]     (Wb[512] + Rb[512])
    private float[][] _w = new float[6][];
    private float[][] _b = new float[6][];
    private int[] _inDim = new int[6];
    private int[] _outDim = new int[6];

    private static ulong ReadVarint(byte[] data, ref int pos) {
        ulong res = 0; int shift = 0;
        while (pos < data.Length) {
            byte b = data[pos++];
            res |= (ulong)(b & 0x7F) << shift;
            if ((b & 0x80) == 0) break;
            shift += 7;
        }
        return res;
    }

    private static void SkipField(byte[] data, ref int pos, int wt) {
        switch (wt) {
            case 0: ReadVarint(data, ref pos); break;
            case 1: pos += 8; break;
            case 2: int slen = (int)ReadVarint(data, ref pos); pos += slen; break;
            case 5: pos += 4; break;
            default: throw new InvalidDataException("Unknown protobuf wire type: " + wt);
        }
    }

    private static void ParseTensor(byte[] data, int start, int end, Dictionary<string, Tuple<long[], float[]>> map) {
        int pos = start;
        var dims = new List<long>();
        string name = "";
        int rawPos = -1, rawLen = 0;
        var fltList = new List<float>();

        while (pos < end) {
            ulong tag = ReadVarint(data, ref pos);
            int fn = (int)(tag >> 3), wt = (int)(tag & 7);
            if (fn == 1 && wt == 0) dims.Add((long)ReadVarint(data, ref pos));
            else if (fn == 1 && wt == 2) {
                int len = (int)ReadVarint(data, ref pos); int e = pos + len;
                while (pos < e) dims.Add((long)ReadVarint(data, ref pos));
            } else if (fn == 4 && wt == 2) {
                int len = (int)ReadVarint(data, ref pos); int e = pos + len;
                while (pos + 4 <= e) { fltList.Add(BitConverter.ToSingle(data, pos)); pos += 4; }
            } else if (fn == 4 && wt == 5) {
                fltList.Add(BitConverter.ToSingle(data, pos)); pos += 4;
            } else if (fn == 8 && wt == 2) {
                int len = (int)ReadVarint(data, ref pos);
                name = Encoding.UTF8.GetString(data, pos, len);
                pos += len;
            } else if (fn == 9 && wt == 2) {
                rawLen = (int)ReadVarint(data, ref pos);
                rawPos = pos;
                pos += rawLen;
            } else {
                SkipField(data, ref pos, wt);
            }
        }

        if (string.IsNullOrEmpty(name)) return;
        float[] vals = null;
        if (rawPos >= 0 && rawLen > 0) {
            vals = new float[rawLen / 4];
            Buffer.BlockCopy(data, rawPos, vals, 0, rawLen);
        } else if (fltList.Count > 0) {
            vals = fltList.ToArray();
        }
        if (vals != null) map[name] = Tuple.Create(dims.ToArray(), vals);
    }

    public DouZeroPureNet(string onnxPath) {
        LoadFromBytes(File.ReadAllBytes(onnxPath), onnxPath);
    }

    public DouZeroPureNet(byte[] data, string sourceLabel = "<memory>") {
        LoadFromBytes(data, sourceLabel);
    }

    private void LoadFromBytes(byte[] data, string sourceLabel) {
        var inits = new Dictionary<string, Tuple<long[], float[]>>();

        int pos = 0;
        while (pos < data.Length) {
            ulong tag = ReadVarint(data, ref pos);
            int fn = (int)(tag >> 3), wt = (int)(tag & 7);
            if (fn == 7 && wt == 2) {
                int gLen = (int)ReadVarint(data, ref pos);
                int gEnd = pos + gLen;
                while (pos < gEnd) {
                    ulong gtag = ReadVarint(data, ref pos);
                    int gfn = (int)(gtag >> 3), gwt = (int)(gtag & 7);
                    if (gfn == 5 && gwt == 2) {
                        int tLen = (int)ReadVarint(data, ref pos);
                        ParseTensor(data, pos, pos + tLen, inits);
                        pos += tLen;
                    } else {
                        SkipField(data, ref pos, gwt);
                    }
                }
            } else {
                SkipField(data, ref pos, wt);
            }
        }

        foreach (var kv in inits) {
            var d = kv.Value.Item1;
            if (d.Length == 3 && d[0] == 1 && d[1] == 512 && d[2] == 162) _lstmW = kv.Value.Item2;
            else if (d.Length == 3 && d[0] == 1 && d[1] == 512 && d[2] == 128) _lstmR = kv.Value.Item2;
            else if (d.Length == 2 && d[0] == 1 && d[1] == 1024) _lstmB = kv.Value.Item2;
        }
        if (_lstmW == null || _lstmR == null || _lstmB == null)
            throw new InvalidDataException("LSTM weights not found in " + sourceLabel);

        for (int i = 0; i < 6; i++) {
            string wk = "base.dense" + (i + 1) + ".weight";
            string bk = "base.dense" + (i + 1) + ".bias";
            if (!inits.ContainsKey(wk) || !inits.ContainsKey(bk))
                throw new InvalidDataException("Missing dense layer " + (i + 1) + " in " + sourceLabel);
            var wtup = inits[wk];
            _outDim[i] = (int)wtup.Item1[0];
            _inDim[i] = (int)wtup.Item1[1];
            _w[i] = wtup.Item2;
            _b[i] = inits[bk].Item2;
        }
        XDim = _inDim[0] - 128; // 373 for Landlord, 484 for Farmer
    }

    private static float Sigmoid(float v) {
        return 1.0f / (1.0f + (float)Math.Exp(-v));
    }

    public float[] RunLstm(float[] z810) {
        const int H = 128;
        const int IN = 162;
        float[] h = new float[H];
        float[] c = new float[H];
        float[] gates = new float[4 * H];

        for (int step = 0; step < 5; step++) {
            int zOff = step * IN;
            for (int g = 0; g < 4 * H; g++) {
                float sum = _lstmB[g] + _lstmB[4 * H + g];
                int wRow = g * IN;
                for (int k = 0; k < IN; k++) {
                    float xv = z810[zOff + k];
                    if (xv != 0f) sum += _lstmW[wRow + k] * xv;
                }
                int rRow = g * H;
                for (int k = 0; k < H; k++) {
                    sum += _lstmR[rRow + k] * h[k];
                }
                gates[g] = sum;
            }
            for (int k = 0; k < H; k++) {
                float gi = Sigmoid(gates[k]);
                float go = Sigmoid(gates[H + k]);
                float gf = Sigmoid(gates[2 * H + k]);
                float gc = (float)Math.Tanh(gates[3 * H + k]);
                float nc = gf * c[k] + gi * gc;
                c[k] = nc;
                h[k] = go * (float)Math.Tanh(nc);
            }
        }
        return h;
    }

    public float[] EvaluateBatch(float[] z810, float[] xBatch, int n) {
        float[] lstmOut = RunLstm(z810);
        float[] outputs = new float[n];
        int xDim = XDim;
        int d0In = _inDim[0];

        float[] l1Base = new float[512];
        float[] w0 = _w[0];
        float[] b0 = _b[0];
        for (int o = 0; o < 512; o++) {
            float s = b0[o];
            int row = o * d0In;
            for (int k = 0; k < 128; k++) s += w0[row + k] * lstmOut[k];
            l1Base[o] = s;
        }

        Parallel.For(0, n, idx => {
            float[] a = new float[512];
            float[] b = new float[512];
            int xOff = idx * xDim;

            int[] nz = new int[xDim];
            int nzCnt = 0;
            for (int k = 0; k < xDim; k++) {
                if (xBatch[xOff + k] != 0f) nz[nzCnt++] = k;
            }

            for (int o = 0; o < 512; o++) {
                float s = l1Base[o];
                int row = o * d0In + 128;
                for (int j = 0; j < nzCnt; j++) {
                    int k = nz[j];
                    s += w0[row + k] * xBatch[xOff + k];
                }
                a[o] = s > 0f ? s : 0f;
            }

            for (int layer = 1; layer <= 4; layer++) {
                float[] wl = _w[layer];
                float[] bl = _b[layer];
                int[] anz = new int[512];
                int anzCnt = 0;
                for (int k = 0; k < 512; k++) if (a[k] != 0f) anz[anzCnt++] = k;

                for (int o = 0; o < 512; o++) {
                    float s = bl[o];
                    int row = o * 512;
                    for (int j = 0; j < anzCnt; j++) {
                        int k = anz[j];
                        s += wl[row + k] * a[k];
                    }
                    b[o] = s > 0f ? s : 0f;
                }
                var tmp = a; a = b; b = tmp;
            }

            float[] w5 = _w[5];
            float outV = _b[5][0];
            for (int k = 0; k < 512; k++) outV += w5[k] * a[k];
            outputs[idx] = outV;
        });

        return outputs;
    }
}

public class DouZeroEngine {
    private DouZeroPureNet _landlordNet;
    private DouZeroPureNet _upNet;
    private DouZeroPureNet _downNet;
    public bool IsLoaded { get; private set; }
    public string LoadError { get; private set; }

    private DouZeroEngine() {}

    private static byte[] ReadEmbeddedModelBytes(Assembly asm, string baseName) {
        string gzName = baseName + ".gz";
        using (Stream gzStream = asm.GetManifestResourceStream(gzName)) {
            if (gzStream != null) {
                using (var gzip = new GZipStream(gzStream, CompressionMode.Decompress))
                using (var ms = new MemoryStream()) {
                    gzip.CopyTo(ms);
                    return ms.ToArray();
                }
            }
        }
        using (Stream rawStream = asm.GetManifestResourceStream(baseName)) {
            if (rawStream != null) {
                using (var ms = new MemoryStream()) {
                    rawStream.CopyTo(ms);
                    return ms.ToArray();
                }
            }
        }
        return null;
    }

    public static DouZeroEngine FromEmbeddedResources(Assembly asm = null) {
        var eng = new DouZeroEngine();
        try {
            if (asm == null) asm = Assembly.GetExecutingAssembly();
            byte[] bL = ReadEmbeddedModelBytes(asm, "landlord.onnx");
            byte[] bU = ReadEmbeddedModelBytes(asm, "landlord_up.onnx");
            byte[] bD = ReadEmbeddedModelBytes(asm, "landlord_down.onnx");
            if (bL == null || bU == null || bD == null) {
                eng.LoadError = "Missing embedded DouZero ONNX resources";
                eng.IsLoaded = false;
                return eng;
            }
            eng._landlordNet = new DouZeroPureNet(bL, "embedded:landlord.onnx");
            eng._upNet = new DouZeroPureNet(bU, "embedded:landlord_up.onnx");
            eng._downNet = new DouZeroPureNet(bD, "embedded:landlord_down.onnx");
            eng.IsLoaded = true;
            eng.LoadError = "";
        } catch (Exception ex) {
            eng.IsLoaded = false;
            eng.LoadError = ex.Message;
        }
        return eng;
    }

    public DouZeroEngine(string modelDir) {
        try {
            string pL = Path.Combine(modelDir, "landlord.onnx");
            string pU = Path.Combine(modelDir, "landlord_up.onnx");
            string pD = Path.Combine(modelDir, "landlord_down.onnx");
            if (!File.Exists(pL) || !File.Exists(pU) || !File.Exists(pD)) {
                LoadError = "Missing DouZero ONNX model files in " + modelDir;
                IsLoaded = false;
                return;
            }
            _landlordNet = new DouZeroPureNet(pL);
            _upNet = new DouZeroPureNet(pU);
            _downNet = new DouZeroPureNet(pD);
            IsLoaded = true;
            LoadError = "";
        } catch (Exception ex) {
            IsLoaded = false;
            LoadError = ex.Message;
        }
    }

    public static void WriteCards54(int[] counts, float[] dst, int offset) {
        if (counts == null) return;
        for (int r = 0; r <= 12; r++) {
            int n = counts[r];
            if (n <= 0) continue;
            int colBase = offset + r * 4;
            if (n >= 1) dst[colBase + 0] = 1f;
            if (n >= 2) dst[colBase + 1] = 1f;
            if (n >= 3) dst[colBase + 2] = 1f;
            if (n >= 4) dst[colBase + 3] = 1f;
        }
        if (counts[13] >= 1) dst[offset + 52] = 1f;
        if (counts[14] >= 1) dst[offset + 53] = 1f;
    }

    public static void WriteOneHotLeft(int n, int maxN, float[] dst, int offset) {
        if (n >= 1 && n <= maxN) dst[offset + (n - 1)] = 1f;
    }

    public static void WriteOneHotBomb(int b, float[] dst, int offset) {
        if (b < 0) b = 0;
        if (b > 14) b = 14;
        dst[offset + b] = 1f;
    }

    public static float[] EncodeZ(List<int[]> actionHistory) {
        float[] z = new float[5 * 162];
        if (actionHistory == null || actionHistory.Count == 0) return z;
        int avail = Math.Min(15, actionHistory.Count);
        int startSrc = actionHistory.Count - avail;
        int offsetSlots = 15 - avail;
        for (int i = 0; i < avail; i++) {
            int slot = offsetSlots + i;
            int row = slot / 3;
            int k = slot % 3;
            WriteCards54(actionHistory[startSrc + i], z, row * 162 + k * 54);
        }
        return z;
    }

    public float[] RunBatch(DzRole role, float[] z810, float[] xBatch, int n) {
        DouZeroPureNet net = (role == DzRole.Landlord) ? _landlordNet :
                             (role == DzRole.LandlordUp ? _upNet : _downNet);
        return net.EvaluateBatch(z810, xBatch, n);
    }

    // Reserve strict 0.0% / 100.0% exclusively for mathematically proven deterministic endgames;
    // clamp neural Q-value estimates to [0.5%, 99.5%] so Q-overshoot never creates fake 100% -> 85% drops!
    public static double QToWinRatePct(float q) {
        double wp = (q + 1.0) * 50.0;
        if (wp < 0.5) wp = 0.5;
        if (wp > 99.5) wp = 99.5;
        return Math.Round(wp, 1);
    }

    // Clockwise turn order: Me(0) -> Left(2) -> Right(1) -> Me(0)
    // - If Right(1) is Landlord: Right -> Me -> Left => Me is LandlordDown!
    // - If Left(2)  is Landlord: Left -> Right -> Me => Me is LandlordUp!
    public static DzRole GetMyRole(int landlordSeat) {
        if (landlordSeat == 0) return DzRole.Landlord;
        if (landlordSeat == 1) return DzRole.LandlordDown;
        return DzRole.LandlordUp;
    }

    // ============================================================
    // 1. Real-Time Neural In-Game Move Solver (DouZero WP + Exact Endgame Guard)
    // ============================================================
    public SolverAdviceResult SolveTurnNeural(
        int[] myHand,
        int[] unknownPool,
        int[] unplayedBottom,
        int landlordSeat,
        int leaderSeat,
        int[] tablePlayCounts,
        int rightCardCount,
        int leftCardCount,
        int[] rightPlayedTotal,
        int[] leftPlayedTotal,
        int[] lastRightMove,
        int[] lastLeftMove,
        List<int[]> actionHistory,
        int bombsPlayed,
        bool forceNoPlayBanner = false) {

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = new SolverAdviceResult { Mode = "PLAY" };

        int myTot = DouDizhuAI.TotalCount(myHand);
        if (myTot == 0) {
            res.Mode = "IDLE";
            res.WinRatePct = 100.0;
            res.Headline = "已出完手牌！";
            res.ReasonTag = "🏆 胜利";
            res.Subline = "本局结束";
            sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
            return res;
        }

        int myTurns; double myScore;
        DouDizhuAI.EvaluateHand(myHand, out myTurns, out myScore);
        res.EstimatedTurns = myTurns;

        bool hasTableCards = (leaderSeat != 0 && tablePlayCounts != null && DouDizhuAI.TotalCount(tablePlayCounts) > 0);
        DdzMove prevMove = hasTableCards ? DouDizhuAI.ParsePlayedCards(tablePlayCounts) : DdzMove.CreatePass();

        // CRITICAL GUARD: Never degrade a partially-recognized table play (e.g. K Q J 10 missing A) into Free Lead!
        if (hasTableCards && !prevMove.IsValid && !forceNoPlayBanner) {
            res.Mode = "WAIT";
            res.WinRatePct = -1.0;
            res.ReasonTag = "⏳ 牌型待补全";
            res.Headline = "等待桌面牌面识别完整...";
            res.Subline = string.Format("识别到 {0}[{1}] 疑似缺张，绝不误推自由先手",
                (leaderSeat == 2 ? "左家" : "右家"), prevMove.ToDisplayString());
            sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
            return res;
        }

        bool isLead = (!hasTableCards && !forceNoPlayBanner);
        List<DdzMove> legalMoves = forceNoPlayBanner
            ? new List<DdzMove> { DdzMove.CreatePass() }
            : DouDizhuAI.GenerateMoves(myHand, prevMove);

        // Immediate 1-move win check (never when "无牌可出" banner is visible)
        if (!forceNoPlayBanner) {
            foreach (var m in legalMoves) {
                if (m.TotalCards == myTot) {
                    res.WinRatePct = 100.0;
                    res.Headline = "🏆 必胜出牌：" + m.ToDisplayString();
                    res.ReasonTag = "🏆 一手致胜";
                    res.Subline = "直接走完获胜！（" + m.PatternLabel() + " · DouZero）";
                    res.TopMoves.Add(new MoveAdvice { ActionText = m.ToDisplayString(), PatternText = m.PatternLabel(), WinRatePct = 100.0 });
                    sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
                    return res;
                }
            }
        }

        DzRole role = GetMyRole(landlordSeat);
        int n = legalMoves.Count;
        int xDim = (role == DzRole.Landlord) ? 373 : 484;
        int noActionDim = xDim - 54;
        float[] noAction = new float[noActionDim];
        int[] lastActionArr = isLead ? null : (hasTableCards ? prevMove.Counts : null);

        if (role == DzRole.Landlord) {
            // Clockwise when Me(0) is Landlord:
            //   landlord_up   (acts BEFORE Me) = Right (seat 1)
            //   landlord_down (acts AFTER Me)  = Left  (seat 2)
            WriteCards54(myHand, noAction, 0);
            WriteCards54(unknownPool, noAction, 54);
            WriteCards54(lastActionArr, noAction, 108);
            WriteCards54(rightPlayedTotal, noAction, 162); // landlord_up_played
            WriteCards54(leftPlayedTotal, noAction, 216);  // landlord_down_played
            WriteOneHotLeft(rightCardCount, 17, noAction, 270); // landlord_up_num_left
            WriteOneHotLeft(leftCardCount, 17, noAction, 287);  // landlord_down_num_left
            WriteOneHotBomb(bombsPlayed, noAction, 304);
        } else {
            bool landlordIsLeft = (landlordSeat == 2);
            int[] llPlayed = landlordIsLeft ? leftPlayedTotal : rightPlayedTotal;
            int[] tmPlayed = landlordIsLeft ? rightPlayedTotal : leftPlayedTotal;
            int[] llLast   = landlordIsLeft ? lastLeftMove : lastRightMove;
            int[] tmLast   = landlordIsLeft ? lastRightMove : lastLeftMove;
            int llLeft     = landlordIsLeft ? leftCardCount : rightCardCount;
            int tmLeft     = landlordIsLeft ? rightCardCount : leftCardCount;

            WriteCards54(myHand, noAction, 0);
            WriteCards54(unknownPool, noAction, 54);
            WriteCards54(llPlayed, noAction, 108);
            WriteCards54(tmPlayed, noAction, 162);
            WriteCards54(lastActionArr, noAction, 216);
            WriteCards54(llLast, noAction, 270);
            WriteCards54(tmLast, noAction, 324);
            WriteOneHotLeft(llLeft, 20, noAction, 378);
            WriteOneHotLeft(tmLeft, 17, noAction, 398);
            WriteOneHotBomb(bombsPlayed, noAction, 415);
        }

        float[] xBatch = new float[n * xDim];
        for (int i = 0; i < n; i++) {
            int rowOff = i * xDim;
            Buffer.BlockCopy(noAction, 0, xBatch, rowOff * sizeof(float), noActionDim * sizeof(float));
            if (legalMoves[i].Type != MoveType.Pass) {
                WriteCards54(legalMoves[i].Counts, xBatch, rowOff + noActionDim);
            }
        }

        float[] z = EncodeZ(actionHistory);
        float[] qVals = RunBatch(role, z, xBatch, n);

        // Farmer bottom-card threat awareness
        double bottomAdj = 0.0;
        string bottomThreat = "";
        if (role != DzRole.Landlord && unplayedBottom != null) {
            var threatList = new List<string>();
            if (unplayedBottom[14] > 0) { bottomAdj -= 2.5; threatList.Add("大王"); }
            if (unplayedBottom[13] > 0) { bottomAdj -= 1.8; threatList.Add("小王"); }
            if (unplayedBottom[12] > 0) { bottomAdj -= 1.5 * unplayedBottom[12]; threatList.Add("2×" + unplayedBottom[12]); }
            if (threatList.Count > 0) bottomThreat = " · ⚠军阀握底牌:" + string.Join("/", threatList);
        }

        var ranked = new List<MoveAdvice>(n);
        var detByMove = new Dictionary<MoveAdvice, DeterministicEval>();
        DdzMove detPrev = hasTableCards ? prevMove : (forceNoPlayBanner ? new DdzMove { Type = MoveType.Rocket, MainRank = 14, TotalCards = 2, IsValid = true } : prevMove);
        for (int i = 0; i < n; i++) {
            var m = legalMoves[i];
            var det = DouDizhuAI.EvaluateDeterministicOutcome(
                myHand, m, detPrev, leaderSeat, landlordSeat,
                leftCardCount, rightCardCount, unknownPool, unplayedBottom);

            double wp;
            if (det.IsCertain) {
                wp = det.WinRatePct; // Exact 0.0% or 100.0%, never clamped!
            } else {
                wp = Math.Max(0.5, Math.Min(99.5, Math.Round(QToWinRatePct(qVals[i]) + bottomAdj, 1)));
                if (wp > det.MaxCapPct) wp = det.MaxCapPct;
            }

            var adv = new MoveAdvice {
                ActionText = m.ToDisplayString(),
                PatternText = m.PatternLabel(),
                WinRatePct = wp,
                IsPass = (m.Type == MoveType.Pass),
                ForceNote = det.Note
            };
            ranked.Add(adv);
            detByMove[adv] = det;
        }
        ranked.Sort((a, b) => {
            int cmp = b.WinRatePct.CompareTo(a.WinRatePct);
            if (cmp != 0) return cmp;
            return a.IsPass.CompareTo(b.IsPass);
        });

        var best = ranked[0];
        var bestDet = detByMove[best];
        res.WinRatePct = best.WinRatePct;
        res.TopMoves = ranked.Take(3).ToList();
        res.Simulations = n;

        bool mateLead = (!isLead && landlordSeat != 0 && leaderSeat != landlordSeat);
        if (bestDet.IsCertain && best.WinRatePct <= 0.0) {
            res.ReasonTag = string.IsNullOrEmpty(bestDet.Tag) ? "💀 确定必败" : bestDet.Tag;
            res.Headline = best.IsPass ? "推荐：放弃不出 (PASS)" : ("推荐出：" + best.ActionText);
        } else if (bestDet.IsCertain && best.WinRatePct >= 100.0) {
            res.ReasonTag = string.IsNullOrEmpty(bestDet.Tag) ? "🏆 确定必胜" : bestDet.Tag;
            res.Headline = best.IsPass ? "推荐：放弃不出 (PASS)" : ("🏆 必胜出牌：" + best.ActionText);
        } else if (legalMoves.Count == 1 && best.IsPass) {
            res.ReasonTag = "⏭ 无牌可压";
            res.Headline = "推荐：放弃不出 (PASS)";
        } else if (best.IsPass) {
            res.ReasonTag = mateLead ? "🛡 队友控场" : "⏸ 战略过牌";
            res.Headline = "推荐：放弃不出 (PASS)";
        } else {
            res.ReasonTag = isLead ? "🎯 DouZero先手" : (mateLead ? "⚡ 接管牌权" : "⚔ DouZero压制");
            res.Headline = "推荐出：" + best.ActionText;
        }

        string ctx = isLead
            ? "自由先手"
            : (hasTableCards
                ? string.Format("压 {0}[{1}]", (leaderSeat == 2 ? "左家" : "右家"), prevMove.ToDisplayString())
                : "桌面提示无牌可出");

        string detNote = string.IsNullOrEmpty(best.ForceNote) ? "" : (" · " + best.ForceNote);

        if (ranked.Count >= 2) {
            var alt = ranked[1];
            res.AltWinRatePct = alt.WinRatePct;
            res.Subline = string.Format("({0}) · 备选：{1} ({2:F1}%) · {3}{4}{5}",
                best.PatternText, alt.ActionText, alt.WinRatePct, ctx, detNote, bottomThreat);
        } else {
            res.Subline = string.Format("({0}) · {1}{2} · 预计{3}手{4}",
                best.PatternText, ctx, detNote, myTurns, bottomThreat);
        }

        sw.Stop();
        res.ElapsedMs = sw.ElapsedMilliseconds;
        return res;
    }

    // ============================================================
    // 2. Bayesian Conditional Neural Bidding Advisor (顺时针两轮夺权条件概率求解)
    // ============================================================
    public SolverAdviceResult EvaluateBiddingNeural(int[] myHand17, int sampleDraws) {
        return EvaluateBiddingConditional(myHand17, -1, new int[] { 0, 0, 0 }, new bool[] { false, false, false }, -1, sampleDraws);
    }

    private static double SigmoidD(double x) {
        return 1.0 / (1.0 + Math.Exp(-x));
    }

    public SolverAdviceResult EvaluateBiddingConditional(
        int[] myHand17,
        int startBidderSeat,   // -1=Unknown, 0=Me, 1=Right, 2=Left
        int[] bidCounts,       // [me, right, left] times chosen "夺权" (0, 1, 2)
        bool[] bidPassed,      // [me, right, left] explicitly passed
        int currentBidLeader,  // -1=None, 0=Me, 1=Right, 2=Left
        int sampleDraws) {

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = new SolverAdviceResult { Mode = "BID", Simulations = sampleDraws };

        int myTurns; double myScore;
        DouDizhuAI.EvaluateHand(myHand17, out myTurns, out myScore);
        res.EstimatedTurns = myTurns;

        int[] bc = (bidCounts != null && bidCounts.Length == 3) ? bidCounts : new int[] { 0, 0, 0 };
        bool[] bp = (bidPassed != null && bidPassed.Length == 3) ? bidPassed : new bool[] { false, false, false };

        var pool37 = new List<int>(37);
        for (int r = 0; r <= 12; r++) {
            int rem = Math.Max(0, 4 - myHand17[r]);
            for (int k = 0; k < rem; k++) pool37.Add(r);
        }
        if (myHand17[13] == 0) pool37.Add(13);
        if (myHand17[14] == 0) pool37.Add(14);

        var rng = new Random(2026 + myHand17[14] * 19 + myHand17[13] * 13 + myHand17[12] * 7);
        float[] zEmpty = new float[5 * 162];

        // Sample 64 full 37-card deals (bottom3 + right17 + left17) and compute Bayesian posterior weights
        // based on who bid ("抢夺上位") vs who passed ("放弃")!
        int totalWorlds = Math.Max(48, sampleDraws * 3);
        var worlds = new List<Tuple<double, int[], double, double>>(totalWorlds); // (weight, bottom3, scR, scL)

        for (int d = 0; d < totalWorlds; d++) {
            var flat = new List<int>(pool37);
            for (int i = flat.Count - 1; i > 0; i--) {
                int j = rng.Next(i + 1);
                int tmp = flat[i]; flat[i] = flat[j]; flat[j] = tmp;
            }
            int[] hBot = new int[15], hR = new int[15], hL = new int[15];
            for (int i = 0; i < 3 && i < flat.Count; i++) hBot[flat[i]]++;
            for (int i = 3; i < 20 && i < flat.Count; i++) hR[flat[i]]++;
            for (int i = 20; i < flat.Count; i++) hL[flat[i]]++;

            double scR, scL;
            double wR = DouDizhuAI.BiddingHandLikelihood(hR, bc[1], bp[1], out scR);
            double wL = DouDizhuAI.BiddingHandLikelihood(hL, bc[2], bp[2], out scL);
            double w = Math.Max(0.015, wR * wL);
            worlds.Add(Tuple.Create(w, hBot, scR, scL));
        }

        // Importance-weighted selection of top representative posterior worlds for neural evaluation
        worlds.Sort((a, b) => b.Item1.CompareTo(a.Item1));
        int evalDraws = Math.Min(Math.Max(18, sampleDraws), worlds.Count);

        bool mySecondChance = (bc[0] >= 1);
        bool allOthersPassed = (bp[1] && bp[2]);
        bool guaranteedIfIBid = mySecondChance || allOthersPassed || (startBidderSeat == 0);

        double sumW = 0.0, sumWeightedLandlordWp = 0.0, sumWeightedLockProb = 0.0;
        double sumWeightedOppStrength = 0.0;

        for (int d = 0; d < evalDraws; d++) {
            var tup = worlds[d];
            double w = tup.Item1;
            int[] hBot = tup.Item2;
            double scR = tup.Item3;
            double scL = tup.Item4;

            int[] h20 = (int[])myHand17.Clone();
            for (int r = 0; r < 15; r++) h20[r] += hBot[r];

            int[] other34 = new int[15];
            for (int r = 0; r <= 12; r++) other34[r] = Math.Max(0, 4 - h20[r]);
            other34[13] = Math.Max(0, 1 - h20[13]);
            other34[14] = Math.Max(0, 1 - h20[14]);

            var leads = DouDizhuAI.GenerateMoves(h20, null);
            int mCnt = Math.Min(leads.Count, 18);
            float[] noAct = new float[319];
            WriteCards54(h20, noAct, 0);
            WriteCards54(other34, noAct, 54);
            WriteOneHotLeft(17, 17, noAct, 270);
            WriteOneHotLeft(17, 17, noAct, 287);
            WriteOneHotBomb(0, noAct, 304);

            float[] xBatch = new float[mCnt * 373];
            for (int i = 0; i < mCnt; i++) {
                Buffer.BlockCopy(noAct, 0, xBatch, i * 373 * sizeof(float), 319 * sizeof(float));
                WriteCards54(leads[i].Counts, xBatch, i * 373 + 319);
            }

            float[] qs = RunBatch(DzRole.Landlord, zEmpty, xBatch, mCnt);
            float bestQ = -2f;
            for (int i = 0; i < qs.Length; i++) if (qs[i] > bestQ) bestQ = qs[i];

            double baseWp = QToWinRatePct(bestQ);
            // Opponent-hand strength conditioning adjustment (DouZero landlord.onnx assumes neutral random farmers;
            // adjust smoothly when observed opponents explicitly bid strong or passed weak!)
            double avgOppSc = (scR + scL) * 0.5; // neutral baseline ~ -4.5
            sumWeightedOppStrength += w * avgOppSc;
            sumWeightedLandlordWp += w * baseWp;

            // Compute exact probability of winning the bid under clockwise 2-bid rule
            double pWinBid = 1.0;
            if (!guaranteedIfIBid) {
                if (bc[2] >= 1 && !bp[2]) pWinBid *= (1.0 - SigmoidD((scL - (-2.3)) / 1.7));
                else if (!bp[2] && bc[2] == 0) pWinBid *= (1.0 - 0.55 * SigmoidD((scL - (-2.6)) / 1.8));
                if (bc[1] >= 1 && !bp[1]) pWinBid *= (1.0 - SigmoidD((scR - (-2.3)) / 1.7));
                else if (!bp[1] && bc[1] == 0) pWinBid *= (1.0 - 0.55 * SigmoidD((scR - (-2.6)) / 1.8));
            }
            sumWeightedLockProb += w * pWinBid;
            sumW += w;
        }

        double rawLandlordWp = sumWeightedLandlordWp / sumW;
        double meanOppSc = sumWeightedOppStrength / sumW;
        // Bayesian opponent-strength delta: each +1.0 above neutral (-4.5) lowers Landlord WP by ~2.6%, bounded [-14, +12]
        double oppStrengthShift = Math.Max(-14.0, Math.Min(12.0, (-4.5 - meanOppSc) * 2.6));
        // Direct observed-action Bayesian shift for crisp responsiveness
        int oppBidSum = bc[1] + bc[2];
        int oppPassSum = (bp[1] ? 1 : 0) + (bp[2] ? 1 : 0);
        double actionShift = (oppPassSum * 3.8) - (oppBidSum * 4.8);
        double condBidPct = Math.Round(Math.Max(5.0, Math.Min(96.0, rawLandlordWp + 0.55 * oppStrengthShift + 0.45 * actionShift)), 1);
        double lockPct = Math.Round(sumWeightedLockProb * 100.0 / sumW, 0);

        // Evaluate conditional Farmer win rate if I pass (picking realistic clockwise role based on likely Landlord!)
        int[] other37 = new int[15];
        for (int r = 0; r <= 12; r++) other37[r] = Math.Max(0, 4 - myHand17[r]);
        other37[13] = Math.Max(0, 1 - myHand17[13]);
        other37[14] = Math.Max(0, 1 - myHand17[14]);

        DzRole likelyFarmerRole = (currentBidLeader == 2) ? DzRole.LandlordUp : DzRole.LandlordDown;

        int[][] sampleLeads = new int[][] {
            new int[] { 0,1,0,0,0,0,0,0,0,0,0,0,0,0,0 },
            new int[] { 0,0,0,1,0,0,0,0,0,0,0,0,0,0,0 },
            new int[] { 0,2,0,0,0,0,0,0,0,0,0,0,0,0,0 }
        };
        double sumFarmerWp = 0.0;
        int validFarmerEval = 0;
        foreach (var lead in sampleLeads) {
            int[] remAfterLead = (int[])other37.Clone();
            bool ok = true;
            for (int r = 0; r < 15; r++) {
                if (remAfterLead[r] < lead[r]) { ok = false; break; }
                remAfterLead[r] -= lead[r];
            }
            if (!ok) continue;

            var prevM = DouDizhuAI.ParsePlayedCards(lead);
            var responses = DouDizhuAI.GenerateMoves(myHand17, prevM);
            int rCnt = Math.Min(responses.Count, 12);
            float[] fNoAct = new float[430];
            WriteCards54(myHand17, fNoAct, 0);
            WriteCards54(remAfterLead, fNoAct, 54);
            WriteCards54(lead, fNoAct, 108);
            WriteCards54(lead, fNoAct, 216);
            WriteCards54(lead, fNoAct, 270);
            WriteOneHotLeft(20 - prevM.TotalCards, 20, fNoAct, 378);
            WriteOneHotLeft(17, 17, fNoAct, 398);
            WriteOneHotBomb(0, fNoAct, 415);

            float[] fxBatch = new float[rCnt * 484];
            for (int i = 0; i < rCnt; i++) {
                Buffer.BlockCopy(fNoAct, 0, fxBatch, i * 484 * sizeof(float), 430 * sizeof(float));
                if (responses[i].Type != MoveType.Pass) {
                    WriteCards54(responses[i].Counts, fxBatch, i * 484 + 430);
                }
            }
            var histList = (likelyFarmerRole == DzRole.LandlordUp)
                ? new List<int[]> { lead, new int[15] }
                : new List<int[]> { lead };
            float[] zLead = EncodeZ(histList);
            float[] fqs = RunBatch(likelyFarmerRole, zLead, fxBatch, rCnt);
            float bestFq = -2f;
            for (int i = 0; i < fqs.Length; i++) if (fqs[i] > bestFq) bestFq = fqs[i];
            sumFarmerWp += QToWinRatePct(bestFq);
            validFarmerEval++;
        }
        double rawFarmerWp = validFarmerEval > 0 ? (sumFarmerWp / validFarmerEval) : 50.0;
        // Calibrate Farmer WP against bidding selection bias:
        // DouZero farmer nets assume a neutral random Landlord; in real play whoever bids to become Landlord
        // holds an above-average hand (stronger if they explicitly bid 1x/2x!).
        double farmerAdj = -6.5;
        if (currentBidLeader == 2) {
            farmerAdj = -11.5 * bc[2] + (bc[1] > 0 ? 4.5 : (bp[1] ? -4.0 : 0.0));
        } else if (currentBidLeader == 1) {
            farmerAdj = -11.5 * bc[1] + (bc[2] > 0 ? 4.5 : (bp[2] ? -4.0 : 0.0));
        } else if (allOthersPassed) {
            farmerAdj = 2.0; // If both opponents passed weak, neither wants Landlord
        }
        double condPassPct = Math.Round(Math.Max(8.0, Math.Min(92.0, rawFarmerWp + farmerAdj)), 1);

        // Game-theoretic risk-adjusted bidding threshold (Landlord plays 2x stakes vs Farmer 1x stakes):
        // Raise required Landlord WP bar when opponents actively contest (stronger enemy hands + higher stakes).
        double bidBar = (oppBidSum >= 2) ? 58.0 : (oppBidSum == 1 ? 54.0 : (allOthersPassed ? 48.0 : 51.0));
        bool recommendBid = (condBidPct >= bidBar);

        res.WinRatePct = recommendBid ? condBidPct : condPassPct;
        res.AltWinRatePct = recommendBid ? condPassPct : condBidPct;

        string lockTag = mySecondChance ? "二次锁死必成"
                       : (allOthersPassed ? "两家皆弃必成"
                       : (startBidderSeat == 0 ? "拥终审权"
                       : ("约" + lockPct.ToString("F0") + "%抢成")));

        if (recommendBid && condBidPct >= 66.0) {
            res.ReasonTag = "⚡ 强牌夺权";
            res.Headline = "✅ 强烈建议夺权（" + lockTag + "）";
        } else if (recommendBid) {
            res.ReasonTag = "⚡ 条件夺权";
            res.Headline = "✅ 建议夺权（" + lockTag + "）";
        } else if (oppBidSum >= 1) {
            res.ReasonTag = "🛡 避强拓荒";
            res.Headline = "❌ 建议放弃（对手强抢）";
        } else {
            res.ReasonTag = "🛡 稳健拓荒";
            res.Headline = "❌ 建议放弃（当拓荒者）";
        }

        string ctxL = bc[2] > 0 ? ("左抢×" + bc[2]) : (bp[2] ? "左弃" : "左待定");
        string ctxR = bc[1] > 0 ? ("右抢×" + bc[1]) : (bp[1] ? "右弃" : "右待定");
        string startStr = (startBidderSeat == 0) ? "始:我" : (startBidderSeat == 2 ? "始:左" : (startBidderSeat == 1 ? "始:右" : ""));
        string prefix = string.IsNullOrEmpty(startStr) ? "" : (startStr + " · ");
        res.Subline = string.Format("{0}军阀 {1:F1}% vs 拓荒 {2:F1}% · {3}/{4} · {5}手",
            prefix, condBidPct, condPassPct, ctxL, ctxR, myTurns);

        res.TopMoves.Add(new MoveAdvice { ActionText = "夺权（当军阀）", PatternText = lockTag, WinRatePct = condBidPct, IsPass = false });
        res.TopMoves.Add(new MoveAdvice { ActionText = "放弃（当拓荒者）", PatternText = "不抢", WinRatePct = condPassPct, IsPass = true });

        sw.Stop();
        res.ElapsedMs = sw.ElapsedMilliseconds;
        return res;
    }
}
