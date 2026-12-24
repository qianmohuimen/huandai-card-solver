using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;

// ============================================================
// Local Specialized Dou Dizhu (环带斗牌) Battle Solver
// - Clockwise Turn Order: Me(0) -> Left(2) -> Right(1) -> Me(0)
//   * Seat 2 (Left)  = Next player after Me (我的下家)
//   * Seat 1 (Right) = Previous player before Me (我的上家)
// - Complete legal move generator (all 14 Dou Dizhu patterns)
// - Exact Deterministic Endgame Guard (forced wins 100% / forced losses 0%)
// - Optimal Hand Decomposition + PIMC Monte-Carlo Rollout Engine
// ============================================================

public enum MoveType {
    Pass = 0,
    Single = 1,
    Pair = 2,
    Triple = 3,
    TripleSingle = 4,
    TriplePair = 5,
    Straight = 6,
    PairStraight = 7,
    Airplane = 8,
    AirplaneSingles = 9,
    AirplanePairs = 10,
    FourTwoSingles = 11,
    FourTwoPairs = 12,
    Bomb = 13,
    Rocket = 14
}

public class DdzMove {
    public MoveType Type;
    public int MainRank;   // 0=3, 1=4, ..., 11=A, 12=2, 13=SML, 14=BIG
    public int ChainLen;   // For straights / pair-straights / airplanes
    public int TotalCards;
    public int[] Counts;   // length 15
    public bool IsValid = true;

    public DdzMove() {
        Counts = new int[15];
    }

    public static DdzMove CreatePass() {
        return new DdzMove { Type = MoveType.Pass, MainRank = -1, ChainLen = 0, TotalCards = 0, IsValid = true };
    }

    public bool Beats(DdzMove prev) {
        if (!this.IsValid || this.Type == MoveType.Pass) return false;
        if (prev == null || !prev.IsValid || prev.Type == MoveType.Pass) return true;
        if (this.Type == MoveType.Rocket) return true;
        if (prev.Type == MoveType.Rocket) return false;
        if (this.Type == MoveType.Bomb) {
            if (prev.Type != MoveType.Bomb) return true;
            return this.MainRank > prev.MainRank;
        }
        if (prev.Type == MoveType.Bomb) return false;
        return this.Type == prev.Type && this.ChainLen == prev.ChainLen && this.TotalCards == prev.TotalCards && this.MainRank > prev.MainRank;
    }

    public string ToDisplayString() {
        if (Type == MoveType.Pass) return "放弃不出 (PASS)";
        if (Type == MoveType.Rocket) return "王炸 (大王+小王)";
        var sb = new StringBuilder();
        for (int r = 14; r >= 0; r--) {
            for (int k = 0; k < Counts[r]; k++) {
                if (sb.Length > 0) sb.Append(' ');
                sb.Append(DouDizhuAI.RankNames[r]);
            }
        }
        return sb.ToString();
    }

    public string PatternLabel() {
        switch (Type) {
            case MoveType.Pass: return "过牌";
            case MoveType.Single: return "单张";
            case MoveType.Pair: return "对子";
            case MoveType.Triple: return "三张";
            case MoveType.TripleSingle: return "三带一";
            case MoveType.TriplePair: return "三带对";
            case MoveType.Straight: return ChainLen + "连顺";
            case MoveType.PairStraight: return ChainLen + "连对";
            case MoveType.Airplane: return "飞机";
            case MoveType.AirplaneSingles: return "飞机带单";
            case MoveType.AirplanePairs: return "飞机带对";
            case MoveType.FourTwoSingles: return "四带二";
            case MoveType.FourTwoPairs: return "四带两对";
            case MoveType.Bomb: return "炸弹";
            case MoveType.Rocket: return "王炸";
            default: return "";
        }
    }
}

public class MoveAdvice {
    public string ActionText;
    public string PatternText;
    public double WinRatePct;
    public bool IsPass;
    public string ForceNote;
}

public class DeterministicEval {
    public bool IsCertain;
    public double WinRatePct;  // 0.0 or 100.0 when IsCertain == true
    public double MaxCapPct = 100.0; // Upper bound on win rate (e.g., feeding single to 1-card opponent)
    public string Tag = "";
    public string Note = "";
}

public class SolverAdviceResult {
    public string Mode;           // "BID" | "PLAY" | "IDLE"
    public double WinRatePct;
    public double AltWinRatePct;
    public string Headline;
    public string Subline;
    public string ReasonTag;
    public int EstimatedTurns;
    public int Simulations;
    public long ElapsedMs;
    public List<MoveAdvice> TopMoves = new List<MoveAdvice>();
}

public static class DouDizhuAI {
    // Internal index: 0="3", 1="4", ..., 7="10", 8="J", 9="Q", 10="K", 11="A", 12="2", 13="小", 14="大"
    public static readonly string[] RankNames = {
        "3", "4", "5", "6", "7", "8", "9", "10", "J", "Q", "K", "A", "2", "小", "大"
    };

    // Clockwise turn order on Endfield table: Me(0) -> Left(2) -> Right(1) -> Me(0)
    public static int NextSeat(int seat) { return (seat + 2) % 3; }
    public static int PrevSeat(int seat) { return (seat + 1) % 3; }

    public static bool IsOpponent(int mySeat, int targetSeat, int landlordSeat) {
        if (targetSeat == mySeat) return false;
        if (mySeat == landlordSeat) return true;
        return targetSeat == landlordSeat;
    }

    public static int NameToIndex(string name) {
        if (name == "BIG" || name == "大") return 14;
        if (name == "SML" || name == "小") return 13;
        for (int i = 0; i < 13; i++) {
            if (RankNames[i] == name) return i;
        }
        return -1;
    }

    public static int[] RanksToCounts(object[] ranks) {
        int[] c = new int[15];
        if (ranks == null) return c;
        foreach (var obj in ranks) {
            if (obj == null) continue;
            int idx = NameToIndex(obj.ToString());
            if (idx >= 0) c[idx]++;
        }
        return c;
    }

    public static int[] RanksToCounts(string[] ranks) {
        int[] c = new int[15];
        if (ranks == null) return c;
        foreach (var r in ranks) {
            if (r == null) continue;
            int idx = NameToIndex(r);
            if (idx >= 0) c[idx]++;
        }
        return c;
    }

    public static int TotalCount(int[] c) {
        if (c == null) return 0;
        int s = 0;
        for (int i = 0; i < 15; i++) s += c[i];
        return s;
    }

    public static bool HandContainsMove(int[] hand, DdzMove m) {
        if (m == null) return false;
        if (m.Type == MoveType.Pass) return true;
        if (hand == null || !m.IsValid) return false;
        for (int r = 0; r < 15; r++) {
            if (m.Counts[r] > hand[r]) return false;
        }
        return true;
    }

    // Parse an observed set of played cards into a strictly validated DdzMove
    public static DdzMove ParsePlayedCards(int[] c) {
        int tot = TotalCount(c);
        if (tot == 0) return DdzMove.CreatePass();

        if (tot == 2 && c[13] == 1 && c[14] == 1) {
            return new DdzMove { Type = MoveType.Rocket, MainRank = 14, TotalCards = 2, Counts = (int[])c.Clone(), IsValid = true };
        }

        int maxRank = -1;
        var singles = new List<int>();
        var pairs = new List<int>();
        var triples = new List<int>();
        var quads = new List<int>();
        for (int r = 0; r < 15; r++) {
            if (c[r] > 0) maxRank = r;
            if (c[r] == 1) singles.Add(r);
            else if (c[r] == 2) pairs.Add(r);
            else if (c[r] == 3) triples.Add(r);
            else if (c[r] == 4) quads.Add(r);
        }

        if (tot == 1) return new DdzMove { Type = MoveType.Single, MainRank = singles[0], TotalCards = 1, Counts = (int[])c.Clone(), IsValid = true };
        if (tot == 2 && pairs.Count == 1) return new DdzMove { Type = MoveType.Pair, MainRank = pairs[0], TotalCards = 2, Counts = (int[])c.Clone(), IsValid = true };
        if (tot == 3 && triples.Count == 1) return new DdzMove { Type = MoveType.Triple, MainRank = triples[0], TotalCards = 3, Counts = (int[])c.Clone(), IsValid = true };
        if (tot == 4 && quads.Count == 1) return new DdzMove { Type = MoveType.Bomb, MainRank = quads[0], TotalCards = 4, Counts = (int[])c.Clone(), IsValid = true };
        if (tot == 4 && triples.Count == 1) return new DdzMove { Type = MoveType.TripleSingle, MainRank = triples[0], TotalCards = 4, Counts = (int[])c.Clone(), IsValid = true };
        if (tot == 5 && triples.Count == 1 && pairs.Count == 1) return new DdzMove { Type = MoveType.TriplePair, MainRank = triples[0], TotalCards = 5, Counts = (int[])c.Clone(), IsValid = true };

        // Straight (5..12 singles, all <= A (11))
        if (tot >= 5 && singles.Count == tot && singles[singles.Count - 1] <= 11 &&
            singles[singles.Count - 1] - singles[0] == tot - 1) {
            return new DdzMove { Type = MoveType.Straight, MainRank = singles[0], ChainLen = tot, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = true };
        }

        // PairStraight (3..10 consecutive pairs, all <= A (11))
        if (tot >= 6 && tot % 2 == 0 && pairs.Count * 2 == tot && pairs[pairs.Count - 1] <= 11 &&
            pairs[pairs.Count - 1] - pairs[0] == pairs.Count - 1) {
            return new DdzMove { Type = MoveType.PairStraight, MainRank = pairs[0], ChainLen = pairs.Count, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = true };
        }

        // Four with two singles or two pairs
        if (quads.Count == 1 && tot == 6) {
            return new DdzMove { Type = MoveType.FourTwoSingles, MainRank = quads[0], TotalCards = 6, Counts = (int[])c.Clone(), IsValid = true };
        }
        if (quads.Count == 1 && tot == 8 && pairs.Count == 2) {
            return new DdzMove { Type = MoveType.FourTwoPairs, MainRank = quads[0], TotalCards = 8, Counts = (int[])c.Clone(), IsValid = true };
        }

        // Airplanes (2..6 consecutive triples <= A)
        var tRanks = new List<int>();
        for (int r = 0; r <= 11; r++) if (c[r] >= 3) tRanks.Add(r);
        if (tRanks.Count >= 2) {
            for (int i = 0; i < tRanks.Count; ) {
                int j = i;
                while (j + 1 < tRanks.Count && tRanks[j + 1] == tRanks[j] + 1) j++;
                int len = j - i + 1;
                if (len >= 2) {
                    for (int k = len; k >= 2; k--) {
                        if (tot == k * 3) return new DdzMove { Type = MoveType.Airplane, MainRank = tRanks[i], ChainLen = k, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = true };
                        if (tot == k * 4) return new DdzMove { Type = MoveType.AirplaneSingles, MainRank = tRanks[i], ChainLen = k, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = true };
                        if (tot == k * 5 && pairs.Count == k && singles.Count == 0 && quads.Count == 0) {
                            return new DdzMove { Type = MoveType.AirplanePairs, MainRank = tRanks[i], ChainLen = k, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = true };
                        }
                    }
                }
                i = j + 1;
            }
        }

        // Invalid/unrecognized combination (e.g. noisy mid-animation frame): mark IsValid = false!
        return new DdzMove { Type = MoveType.Single, MainRank = maxRank, TotalCards = tot, Counts = (int[])c.Clone(), IsValid = false };
    }

    // Check whether ANY subset of unknownPool of size <= maxCards could legally beat prevMove
    public static bool CanPoolPossiblyBeat(int[] unknownPool, int maxCards, DdzMove prev) {
        if (prev == null || !prev.IsValid || prev.Type == MoveType.Pass) return maxCards > 0;
        if (prev.Type == MoveType.Rocket || maxCards <= 0 || unknownPool == null) return false;

        // Rocket possible?
        if (maxCards >= 2 && unknownPool[13] >= 1 && unknownPool[14] >= 1) return true;

        // Bomb possible?
        if (maxCards >= 4) {
            int minBomb = (prev.Type == MoveType.Bomb) ? prev.MainRank + 1 : 0;
            for (int r = minBomb; r <= 12; r++) {
                if (unknownPool[r] >= 4) return true;
            }
        }

        if (prev.Type == MoveType.Bomb) return false;
        if (maxCards < prev.TotalCards) return false;

        switch (prev.Type) {
            case MoveType.Single:
                for (int r = prev.MainRank + 1; r < 15; r++) if (unknownPool[r] >= 1) return true;
                return false;
            case MoveType.Pair:
                for (int r = prev.MainRank + 1; r <= 12; r++) if (unknownPool[r] >= 2) return true;
                return false;
            case MoveType.Triple:
            case MoveType.TripleSingle:
            case MoveType.TriplePair:
                for (int r = prev.MainRank + 1; r <= 12; r++) {
                    if (unknownPool[r] >= 3) {
                        if (prev.Type == MoveType.Triple) return true;
                        if (prev.Type == MoveType.TripleSingle && TotalCount(unknownPool) >= 4) return true;
                        if (prev.Type == MoveType.TriplePair) {
                            for (int p = 0; p <= 12; p++) if (p != r && unknownPool[p] >= 2) return true;
                        }
                    }
                }
                return false;
            case MoveType.Straight:
                for (int s = prev.MainRank + 1; s <= 12 - prev.ChainLen; s++) {
                    bool ok = true;
                    for (int k = 0; k < prev.ChainLen; k++) if (unknownPool[s + k] < 1) { ok = false; break; }
                    if (ok) return true;
                }
                return false;
            case MoveType.PairStraight:
                for (int s = prev.MainRank + 1; s <= 12 - prev.ChainLen; s++) {
                    bool ok = true;
                    for (int k = 0; k < prev.ChainLen; k++) if (unknownPool[s + k] < 2) { ok = false; break; }
                    if (ok) return true;
                }
                return false;
            default:
                // Conservative true for complex airplanes / four-two when card count suffices
                return true;
        }
    }

    // Check if remaining cards of a player are guaranteed to go out in 1 lead turn
    private static bool IsGuaranteedOneShotLead(int cardCount, int[] unknownPool, int totalOtherPool) {
        if (cardCount <= 1) return true;
        if (cardCount == 2 && unknownPool != null && totalOtherPool == 2) {
            var m = ParsePlayedCards(unknownPool);
            return m.IsValid && (m.Type == MoveType.Pair || m.Type == MoveType.Rocket);
        }
        return false;
    }

    // Exact Deterministic Endgame & Single-Card Guard (Clockwise: Me(0) -> Left(2) -> Right(1) -> Me(0))
    public static DeterministicEval EvaluateDeterministicOutcome(
        int[] myHand,
        DdzMove cand,
        DdzMove prevMove,
        int leaderSeat,
        int landlordSeat,
        int leftCardCount,
        int rightCardCount,
        int[] unknownPool,
        int[] unplayedBottom) {

        var ev = new DeterministicEval();
        int myTot = TotalCount(myHand);
        int poolTot = TotalCount(unknownPool);

        // 1. Immediate 1-move win!
        if (cand.Type != MoveType.Pass && cand.TotalCards == myTot) {
            ev.IsCertain = true;
            ev.WinRatePct = 100.0;
            ev.Tag = "🏆 一手致胜";
            ev.Note = "直接走完获胜";
            return ev;
        }

        // 2. Absolute unbeatably large play + remaining cards go out in 1 turn -> 100% Forced Win!
        if (cand.Type != MoveType.Pass) {
            int[] rem = (int[])myHand.Clone();
            for (int r = 0; r < 15; r++) rem[r] -= cand.Counts[r];
            var remMove = ParsePlayedCards(rem);
            if (remMove.IsValid && remMove.Type != MoveType.Pass) {
                bool leftCanBeat = CanPoolPossiblyBeat(unknownPool, leftCardCount, cand);
                bool rightCanBeat = CanPoolPossiblyBeat(unknownPool, rightCardCount, cand);
                if (!leftCanBeat && !rightCanBeat) {
                    ev.IsCertain = true;
                    ev.WinRatePct = 100.0;
                    ev.Tag = "🏆 必胜牌权";
                    ev.Note = "外牌无人能压，下轮一手走完";
                    return ev;
                }
            }
        }

        // 3. PASS analysis in Clockwise order: Me(0) PASS -> next actor is Left(2)
        if (cand.Type == MoveType.Pass && leaderSeat != 0 && prevMove != null && prevMove.Type != MoveType.Pass) {
            if (leaderSeat == 2) {
                // Left(2) played, Right(1) already passed, now Me(0) passes -> FREE LEAD IMMEDIATELY RETURNS TO LEFT(2)!
                bool leftIsOpp = IsOpponent(0, 2, landlordSeat);
                if (IsGuaranteedOneShotLead(leftCardCount, unknownPool, poolTot)) {
                    ev.IsCertain = true;
                    if (leftIsOpp) {
                        ev.WinRatePct = 0.0;
                        ev.Tag = "💀 确定必败";
                        ev.Note = string.Format("放弃后左家剩{0}张获得自由牌权必走", Math.Max(1, leftCardCount));
                    } else {
                        ev.WinRatePct = 100.0;
                        ev.Tag = "🏆 放队友必胜";
                        ev.Note = string.Format("放弃让左家队友剩{0}张直接走完", Math.Max(1, leftCardCount));
                    }
                    return ev;
                }
            } else if (leaderSeat == 1) {
                // Right(1) played prevMove; if Me(0) passes, Left(2) must beat prevMove or free lead returns to Right(1)
                bool leftCanBeat = CanPoolPossiblyBeat(unknownPool, leftCardCount, prevMove);
                if (!leftCanBeat && IsGuaranteedOneShotLead(rightCardCount, unknownPool, poolTot)) {
                    bool rightIsOpp = IsOpponent(0, 1, landlordSeat);
                    ev.IsCertain = true;
                    if (rightIsOpp) {
                        ev.WinRatePct = 0.0;
                        ev.Tag = "💀 确定必败";
                        ev.Note = string.Format("左家无牌可压，放弃后右家剩{0}张必走", Math.Max(1, rightCardCount));
                    } else {
                        ev.WinRatePct = 100.0;
                        ev.Tag = "🏆 放队友必胜";
                        ev.Note = string.Format("放弃后右家队友剩{0}张必走", Math.Max(1, rightCardCount));
                    }
                    return ev;
                }
            }
        }

        // 4. Feeding a Single card to a 1-card Opponent sitting immediately clockwise after Me (Left, Seat 2)
        if (cand.Type == MoveType.Single && leftCardCount == 1 && IsOpponent(0, 2, landlordSeat) && unknownPool != null && poolTot > 0) {
            // If Left is Landlord and still holds a known unplayed bottom card strictly higher than our single -> 100% forced loss!
            if (landlordSeat == 2 && unplayedBottom != null) {
                for (int r = cand.MainRank + 1; r < 15; r++) {
                    if (unplayedBottom[r] > 0) {
                        ev.IsCertain = true;
                        ev.WinRatePct = 0.0;
                        ev.Tag = "💀 放单必败";
                        ev.Note = "左家军阀已知握有更大底牌且仅剩1张";
                        return ev;
                    }
                }
            }
            int higherCnt = 0;
            for (int r = cand.MainRank + 1; r < 15; r++) higherCnt += unknownPool[r];
            if (higherCnt == poolTot) {
                ev.IsCertain = true;
                ev.WinRatePct = 0.0;
                ev.Tag = "💀 放单必败";
                ev.Note = "外牌全大于此单张，左家剩1张必走";
                return ev;
            }
            if (higherCnt > 0) {
                // Probability Left holds a card higher than our single is higherCnt / poolTot
                double pBeat = (double)higherCnt / poolTot;
                ev.MaxCapPct = Math.Round((1.0 - pBeat) * 100.0, 1);
            }
        }

        return ev;
    }

    // Generate all strategically relevant strictly legal moves
    public static List<DdzMove> GenerateMoves(int[] hand, DdzMove prev) {
        var moves = new List<DdzMove>();
        bool isLead = (prev == null || !prev.IsValid || prev.Type == MoveType.Pass);

        if (!isLead) moves.Add(DdzMove.CreatePass());

        // Rocket
        if (hand[13] >= 1 && hand[14] >= 1) {
            var m = new DdzMove { Type = MoveType.Rocket, MainRank = 14, TotalCards = 2 };
            m.Counts[13] = 1; m.Counts[14] = 1;
            if (m.Beats(prev)) moves.Add(m);
        }

        // Bombs
        for (int r = 0; r <= 12; r++) {
            if (hand[r] == 4) {
                var m = new DdzMove { Type = MoveType.Bomb, MainRank = r, TotalCards = 4 };
                m.Counts[r] = 4;
                if (m.Beats(prev)) moves.Add(m);
            }
        }

        if (!isLead && prev.Type == MoveType.Rocket) return moves;

        // Singles
        if (isLead || prev.Type == MoveType.Single) {
            int start = isLead ? 0 : prev.MainRank + 1;
            for (int r = start; r < 15; r++) {
                if (hand[r] >= 1) {
                    var m = new DdzMove { Type = MoveType.Single, MainRank = r, TotalCards = 1 };
                    m.Counts[r] = 1;
                    moves.Add(m);
                }
            }
        }

        // Pairs
        if (isLead || prev.Type == MoveType.Pair) {
            int start = isLead ? 0 : prev.MainRank + 1;
            for (int r = start; r <= 12; r++) {
                if (hand[r] >= 2) {
                    var m = new DdzMove { Type = MoveType.Pair, MainRank = r, TotalCards = 2 };
                    m.Counts[r] = 2;
                    moves.Add(m);
                }
            }
        }

        // Triples + TripleSingle + TriplePair
        if (isLead || prev.Type == MoveType.Triple || prev.Type == MoveType.TripleSingle || prev.Type == MoveType.TriplePair) {
            int start = isLead ? 0 : prev.MainRank + 1;
            for (int r = start; r <= 12; r++) {
                if (hand[r] < 3) continue;
                if (isLead || prev.Type == MoveType.Triple) {
                    var m = new DdzMove { Type = MoveType.Triple, MainRank = r, TotalCards = 3 };
                    m.Counts[r] = 3;
                    moves.Add(m);
                }
                if (isLead || prev.Type == MoveType.TripleSingle) {
                    int addedK = 0;
                    for (int k = 0; k < 15 && addedK < 3; k++) {
                        if (k == r || hand[k] == 0) continue;
                        if (hand[k] == 1 || addedK == 0 || k <= 10) {
                            var m = new DdzMove { Type = MoveType.TripleSingle, MainRank = r, TotalCards = 4 };
                            m.Counts[r] = 3; m.Counts[k] = 1;
                            moves.Add(m);
                            addedK++;
                        }
                    }
                }
                if (isLead || prev.Type == MoveType.TriplePair) {
                    int addedP = 0;
                    for (int k = 0; k <= 12 && addedP < 2; k++) {
                        if (k == r || hand[k] < 2) continue;
                        if (hand[k] == 2 || addedP == 0) {
                            var m = new DdzMove { Type = MoveType.TriplePair, MainRank = r, TotalCards = 5 };
                            m.Counts[r] = 3; m.Counts[k] = 2;
                            moves.Add(m);
                            addedP++;
                        }
                    }
                }
            }
        }

        // Straights
        if (isLead || prev.Type == MoveType.Straight) {
            int minLen = isLead ? 5 : prev.ChainLen;
            int maxLen = isLead ? 12 : prev.ChainLen;
            int startMin = isLead ? 0 : prev.MainRank + 1;
            for (int s = startMin; s <= 12 - minLen; s++) {
                int len = 0;
                while (s + len <= 11 && hand[s + len] >= 1) {
                    len++;
                    if (len >= minLen && len <= maxLen) {
                        var m = new DdzMove { Type = MoveType.Straight, MainRank = s, ChainLen = len, TotalCards = len };
                        for (int k = 0; k < len; k++) m.Counts[s + k] = 1;
                        moves.Add(m);
                    }
                }
            }
        }

        // PairStraights
        if (isLead || prev.Type == MoveType.PairStraight) {
            int minLen = isLead ? 3 : prev.ChainLen;
            int maxLen = isLead ? 10 : prev.ChainLen;
            int startMin = isLead ? 0 : prev.MainRank + 1;
            for (int s = startMin; s <= 12 - minLen; s++) {
                int len = 0;
                while (s + len <= 11 && hand[s + len] >= 2) {
                    len++;
                    if (len >= minLen && len <= maxLen) {
                        var m = new DdzMove { Type = MoveType.PairStraight, MainRank = s, ChainLen = len, TotalCards = len * 2 };
                        for (int k = 0; k < len; k++) m.Counts[s + k] = 2;
                        moves.Add(m);
                    }
                }
            }
        }

        // Airplanes (bare, +singles, +pairs)
        if (isLead || prev.Type == MoveType.Airplane || prev.Type == MoveType.AirplaneSingles || prev.Type == MoveType.AirplanePairs) {
            int minLen = isLead ? 2 : prev.ChainLen;
            int maxLen = isLead ? 6 : prev.ChainLen;
            int startMin = isLead ? 0 : prev.MainRank + 1;
            for (int s = startMin; s <= 12 - minLen; s++) {
                int len = 0;
                while (s + len <= 11 && hand[s + len] >= 3) {
                    len++;
                    if (len >= minLen && len <= maxLen) {
                        if (isLead || prev.Type == MoveType.Airplane) {
                            var m = new DdzMove { Type = MoveType.Airplane, MainRank = s, ChainLen = len, TotalCards = len * 3 };
                            for (int k = 0; k < len; k++) m.Counts[s + k] = 3;
                            moves.Add(m);
                        }
                        if (isLead || prev.Type == MoveType.AirplaneSingles) {
                            var wings = new List<int>();
                            for (int pass = 0; pass < 2 && wings.Count < len; pass++) {
                                for (int r = 0; r < 15 && wings.Count < len; r++) {
                                    if (r >= s && r < s + len) continue;
                                    if (pass == 0 && hand[r] == 1) wings.Add(r);
                                    else if (pass == 1 && hand[r] >= 2 && hand[r] < 4) {
                                        int take = Math.Min(hand[r], len - wings.Count);
                                        for (int t = 0; t < take; t++) wings.Add(r);
                                    }
                                }
                            }
                            if (wings.Count == len) {
                                var m = new DdzMove { Type = MoveType.AirplaneSingles, MainRank = s, ChainLen = len, TotalCards = len * 4 };
                                for (int k = 0; k < len; k++) m.Counts[s + k] = 3;
                                foreach (int w in wings) m.Counts[w]++;
                                moves.Add(m);
                            }
                        }
                        if (isLead || prev.Type == MoveType.AirplanePairs) {
                            var pw = new List<int>();
                            for (int r = 0; r <= 12 && pw.Count < len; r++) {
                                if (r >= s && r < s + len) continue;
                                if (hand[r] == 2) pw.Add(r);
                            }
                            if (pw.Count == len) {
                                var m = new DdzMove { Type = MoveType.AirplanePairs, MainRank = s, ChainLen = len, TotalCards = len * 5 };
                                for (int k = 0; k < len; k++) m.Counts[s + k] = 3;
                                foreach (int w in pw) m.Counts[w] += 2;
                                moves.Add(m);
                            }
                        }
                    }
                }
            }
        }

        // Four with two singles / pairs
        if (isLead || prev.Type == MoveType.FourTwoSingles || prev.Type == MoveType.FourTwoPairs) {
            int start = isLead ? 0 : prev.MainRank + 1;
            for (int r = start; r <= 12; r++) {
                if (hand[r] < 4) continue;
                if (isLead || prev.Type == MoveType.FourTwoSingles) {
                    var kickers = new List<int>();
                    for (int k = 0; k < 15 && kickers.Count < 2; k++) {
                        if (k == r || hand[k] == 0) continue;
                        if (hand[k] == 1) kickers.Add(k);
                    }
                    if (kickers.Count == 2) {
                        var m = new DdzMove { Type = MoveType.FourTwoSingles, MainRank = r, TotalCards = 6 };
                        m.Counts[r] = 4; m.Counts[kickers[0]]++; m.Counts[kickers[1]]++;
                        moves.Add(m);
                    }
                }
                if (isLead || prev.Type == MoveType.FourTwoPairs) {
                    var pk = new List<int>();
                    for (int k = 0; k <= 12 && pk.Count < 2; k++) {
                        if (k == r || hand[k] != 2) continue;
                        pk.Add(k);
                    }
                    if (pk.Count == 2) {
                        var m = new DdzMove { Type = MoveType.FourTwoPairs, MainRank = r, TotalCards = 8 };
                        m.Counts[r] = 4; m.Counts[pk[0]] += 2; m.Counts[pk[1]] += 2;
                        moves.Add(m);
                    }
                }
            }
        }

        // Strict legality guard: never emit any move that isn't contained in hand or fails to beat prev
        var verified = new List<DdzMove>(moves.Count);
        foreach (var m in moves) {
            if (m.Type == MoveType.Pass) {
                if (!isLead) verified.Add(m);
            } else if (HandContainsMove(hand, m) && (isLead || m.Beats(prev))) {
                verified.Add(m);
            }
        }
        return verified;
    }

    // Fast Optimal Hand Decomposition: returns (EstimatedTurns, HandStrengthScore)
    public static void EvaluateHand(int[] hand, out int turns, out double score) {
        int[] c = (int[])hand.Clone();
        int tot = TotalCount(c);
        if (tot == 0) { turns = 0; score = 100.0; return; }

        int t = 0;
        double ctrl = 0.0;

        if (c[13] == 1 && c[14] == 1) { c[13] = 0; c[14] = 0; t++; ctrl += 5.5; }
        for (int r = 0; r <= 12; r++) {
            if (c[r] == 4) { c[r] = 0; t++; ctrl += 4.2 + r * 0.12; }
        }
        if (c[14] == 1) ctrl += 2.6;
        if (c[13] == 1) ctrl += 2.0;
        ctrl += c[12] * 1.45;
        ctrl += c[11] * 0.55;

        int tripleWings = 0;
        for (int r = 0; r <= 10; ) {
            if (c[r] == 3) {
                int j = r;
                while (j + 1 <= 11 && c[j + 1] == 3) j++;
                int len = j - r + 1;
                if (len >= 2) {
                    for (int k = r; k <= j; k++) c[k] = 0;
                    t++; tripleWings += len; ctrl += 0.8 * len;
                }
                r = j + 1;
            } else r++;
        }

        for (int r = 0; r <= 9; ) {
            if (c[r] == 2) {
                int j = r;
                while (j + 1 <= 11 && c[j + 1] == 2) j++;
                int len = j - r + 1;
                if (len >= 3) {
                    for (int k = r; k <= j; k++) c[k] = 0;
                    t++; ctrl += 0.4 * len;
                }
                r = j + 1;
            } else r++;
        }

        bool foundStr = true;
        while (foundStr) {
            foundStr = false;
            int bestS = -1, bestLen = 0;
            for (int r = 0; r <= 7; ) {
                if (c[r] >= 1) {
                    int j = r;
                    while (j + 1 <= 11 && c[j + 1] >= 1) j++;
                    int len = j - r + 1;
                    if (len >= 5 && len > bestLen) { bestLen = len; bestS = r; }
                    r = j + 1;
                } else r++;
            }
            if (bestS >= 0) {
                for (int k = bestS; k < bestS + bestLen; k++) c[k]--;
                t++; ctrl += 0.35 * bestLen; foundStr = true;
            }
        }

        int remSingles = 0, remPairs = 0;
        for (int r = 0; r < 15; r++) {
            if (c[r] == 3) { t++; tripleWings++; }
            else if (c[r] == 2) { remPairs++; }
            else if (c[r] == 1) { remSingles++; }
        }

        int absorbS = Math.Min(tripleWings, remSingles);
        remSingles -= absorbS;
        tripleWings -= absorbS;
        int absorbP = Math.Min(tripleWings, remPairs);
        remPairs -= absorbP;

        t += remSingles + remPairs;
        if (t < 1) t = 1;

        turns = t;
        score = ctrl - (t * 2.15) - (remSingles * 0.25);
    }

    private static void ApplyMove(int[] hand, DdzMove m) {
        for (int i = 0; i < 15; i++) hand[i] -= m.Counts[i];
    }

    private static void UndoMove(int[] hand, DdzMove m) {
        for (int i = 0; i < 15; i++) hand[i] += m.Counts[i];
    }

    // Fast strategic policy used during Monte-Carlo rollouts (Clockwise: NextSeat)
    private static DdzMove SelectRolloutMove(int[] hand, DdzMove prev, int curSeat, int leaderSeat, int landlordSeat, int[] seatCounts) {
        var moves = GenerateMoves(hand, prev);
        bool isLead = (prev == null || prev.Type == MoveType.Pass);
        int myCount = seatCounts[curSeat];

        foreach (var m in moves) {
            if (m.TotalCards == myCount) return m;
        }

        bool amLandlord = (curSeat == landlordSeat);
        bool leaderIsTeammate = (!isLead && !amLandlord && leaderSeat != landlordSeat);

        // Clockwise next seat: Me(0)->Left(2)->Right(1)->Me(0)
        int nextSeat = NextSeat(curSeat);
        bool opponentAlert = false;
        for (int s = 0; s < 3; s++) {
            if (s == curSeat) continue;
            bool isOpp = amLandlord ? true : (s == landlordSeat);
            if (isOpp && seatCounts[s] <= 2) opponentAlert = true;
        }

        DdzMove best = moves[0];
        double bestVal = -1e9;

        int baseTurns; double baseScore;
        EvaluateHand(hand, out baseTurns, out baseScore);

        foreach (var m in moves) {
            if (m.Type == MoveType.Pass) {
                double passVal = baseScore;
                if (leaderIsTeammate) {
                    if (seatCounts[leaderSeat] <= 1 && leaderSeat == nextSeat) passVal += 50.0;
                    else if (prev.MainRank >= 8 || prev.TotalCards >= 3 || seatCounts[leaderSeat] <= 4) passVal += 3.8;
                    else passVal += 1.2;
                } else {
                    if (seatCounts[leaderSeat] <= 1 && leaderSeat == nextSeat) passVal -= 50.0;
                    else if (opponentAlert) passVal -= 5.5;
                    else if (seatCounts[leaderSeat] <= 5) passVal -= 2.2;
                    else passVal -= 0.4;
                }
                if (passVal > bestVal) { bestVal = passVal; best = m; }
                continue;
            }

            ApplyMove(hand, m);
            int afterTurns; double afterScore;
            EvaluateHand(hand, out afterTurns, out afterScore);
            UndoMove(hand, m);

            double val = afterScore;
            int turnGain = baseTurns - afterTurns;

            if (isLead) {
                val += m.TotalCards * 0.28 + turnGain * 1.15;
                if (m.Type == MoveType.Bomb || m.Type == MoveType.Rocket) {
                    if (afterTurns > 1) val -= 6.5;
                    else val += 4.5;
                }
                if (m.Type == MoveType.Single && seatCounts[nextSeat] == 1 && (amLandlord || nextSeat == landlordSeat)) {
                    val += m.MainRank * 0.45 - 3.5; // Avoid feeding low singles to 1-card next opponent!
                } else {
                    val -= m.MainRank * 0.14;
                }
            } else {
                val += turnGain * 1.10 + m.TotalCards * 0.15;
                if (leaderIsTeammate) {
                    if (m.Type == MoveType.Bomb || m.Type == MoveType.Rocket) val -= 9.0;
                    else if (afterTurns >= 3) val -= 2.2 + m.MainRank * 0.12;
                } else {
                    if (m.Type == MoveType.Bomb || m.Type == MoveType.Rocket) {
                        if (afterTurns <= 2 || opponentAlert) val += 3.5;
                        else val -= 4.8;
                    } else {
                        val -= m.MainRank * 0.10;
                        if (opponentAlert) val += 3.2;
                    }
                }
            }

            if (val > bestVal) { bestVal = val; best = m; }
        }
        return best;
    }

    // Simulate one complete game in Clockwise turn order: 0 -> 2 -> 1 -> 0
    private static bool SimulateGame(int[][] hands, int curSeat, int leaderSeat, DdzMove tablePlay, int landlordSeat) {
        int[] cnts = { TotalCount(hands[0]), TotalCount(hands[1]), TotalCount(hands[2]) };
        int seat = curSeat;
        int leader = leaderSeat;
        DdzMove curPlay = tablePlay;
        int passStreak = 0;

        for (int step = 0; step < 90; step++) {
            if (cnts[0] == 0) return true;
            if (cnts[1] == 0) return (landlordSeat != 0 && landlordSeat != 1);
            if (cnts[2] == 0) return (landlordSeat != 0 && landlordSeat != 2);

            if (seat == leader) {
                curPlay = null;
                passStreak = 0;
            }

            var move = SelectRolloutMove(hands[seat], curPlay, seat, leader, landlordSeat, cnts);
            if (move.Type == MoveType.Pass) {
                passStreak++;
                if (passStreak >= 2) {
                    curPlay = null;
                    passStreak = 0;
                }
            } else {
                ApplyMove(hands[seat], move);
                cnts[seat] -= move.TotalCards;
                if (cnts[seat] == 0) {
                    if (seat == 0) return true;
                    return (landlordSeat != 0 && seat != landlordSeat);
                }
                curPlay = move;
                leader = seat;
                passStreak = 0;
            }
            seat = NextSeat(seat);
        }

        int t0, t1, t2; double s0, s1, s2;
        EvaluateHand(hands[0], out t0, out s0);
        EvaluateHand(hands[1], out t1, out s1);
        EvaluateHand(hands[2], out t2, out s2);
        if (landlordSeat == 0) return t0 <= Math.Min(t1, t2);
        int mate = (landlordSeat == 1) ? 2 : 1;
        return Math.Min(t0, mate == 1 ? t1 : t2) <= (landlordSeat == 1 ? t1 : t2);
    }

    // Deal determinized hands for Right (seat 1) and Left (seat 2), pinning known unplayed Landlord bottom cards!
    private static bool SampleOpponentHands(
        int[] unknownPool, int rightCount, int leftCount,
        int landlordSeat, int[] unplayedBottom, Random rng,
        out int[] rightHand, out int[] leftHand) {

        rightHand = new int[15];
        leftHand = new int[15];
        int[] pool = (int[])unknownPool.Clone();
        int rNeed = Math.Max(0, rightCount);
        int lNeed = Math.Max(0, leftCount);

        if (unplayedBottom != null && (landlordSeat == 1 || landlordSeat == 2)) {
            for (int r = 0; r < 15; r++) {
                int pin = Math.Min(unplayedBottom[r], pool[r]);
                if (pin <= 0) continue;
                if (landlordSeat == 1) {
                    int take = Math.Min(pin, rNeed);
                    rightHand[r] += take; pool[r] -= take; rNeed -= take;
                } else {
                    int take = Math.Min(pin, lNeed);
                    leftHand[r] += take; pool[r] -= take; lNeed -= take;
                }
            }
        }

        var flat = new List<int>(54);
        for (int r = 0; r < 15; r++) {
            for (int k = 0; k < pool[r]; k++) flat.Add(r);
        }
        for (int i = flat.Count - 1; i > 0; i--) {
            int j = rng.Next(i + 1);
            int tmp = flat[i]; flat[i] = flat[j]; flat[j] = tmp;
        }

        int idx = 0;
        while (rNeed > 0 && idx < flat.Count) { rightHand[flat[idx++]]++; rNeed--; }
        while (lNeed > 0 && idx < flat.Count) { leftHand[flat[idx++]]++; lNeed--; }
        return true;
    }

    // ============================================================
    // PUBLIC API 1: Bidding Phase Advisor (开局夺权评估 - 支持顺时针抢夺权贝叶斯条件更新)
    // ============================================================
    private static double SigmoidD(double x) {
        return 1.0 / (1.0 + Math.Exp(-x));
    }

    // Compute likelihood weight of a 17-card hand given observed bid action (bidCnt: 0/1/2, passed: bool)
    public static double BiddingHandLikelihood(int[] hand17, int bidCnt, bool passed, out double handScore) {
        int t; double sc;
        EvaluateHand(hand17, out t, out sc);
        handScore = sc;
        // Typical 17-card EvaluateHand score ranges roughly from -12 (very weak) to +4 (very strong), mean ~ -4.5
        if (bidCnt >= 2) return SigmoidD((sc - (-2.0)) / 1.6);
        if (bidCnt == 1) return SigmoidD((sc - (-3.5)) / 2.0);
        if (passed)      return SigmoidD(((-4.3) - sc) / 2.0);
        return 1.0;
    }

    public static SolverAdviceResult EvaluateBidding(int[] myHand17, int numSims) {
        return EvaluateBiddingConditional(myHand17, -1, new int[] { 0, 0, 0 }, new bool[] { false, false, false }, -1, numSims);
    }

    public static SolverAdviceResult EvaluateBiddingConditional(
        int[] myHand17,
        int startBidderSeat,   // -1=Unknown, 0=Me, 1=Right, 2=Left
        int[] bidCounts,       // [me, right, left] times chosen "夺权" (0, 1, 2)
        bool[] bidPassed,      // [me, right, left] explicitly passed
        int currentBidLeader,  // -1=None, 0=Me, 1=Right, 2=Left
        int numSims) {

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = new SolverAdviceResult { Mode = "BID", Simulations = numSims };
        int myTurns; double myScore;
        EvaluateHand(myHand17, out myTurns, out myScore);
        res.EstimatedTurns = myTurns;

        int[] bc = (bidCounts != null && bidCounts.Length == 3) ? bidCounts : new int[] { 0, 0, 0 };
        bool[] bp = (bidPassed != null && bidPassed.Length == 3) ? bidPassed : new bool[] { false, false, false };

        int[] pool37 = new int[15];
        for (int r = 0; r <= 12; r++) pool37[r] = Math.Max(0, 4 - myHand17[r]);
        pool37[13] = Math.Max(0, 1 - myHand17[13]);
        pool37[14] = Math.Max(0, 1 - myHand17[14]);

        var flatBase = new List<int>(37);
        for (int r = 0; r < 15; r++)
            for (int k = 0; k < pool37[r]; k++) flatBase.Add(r);

        var rng = new Random(1337 + TotalCount(myHand17) * 31 + myHand17[14] * 17 + myHand17[12] * 7);
        int sims = Math.Max(50, numSims);
        double sumW = 0.0, wBidWins = 0.0, wPassWins = 0.0, wLockBid = 0.0;

        // Clockwise (0 -> 2 -> 1 -> 0): does Me clicking "夺权" immediately guarantee becoming Landlord?
        bool mySecondChance = (bc[0] >= 1);
        bool allOthersPassed = (bp[1] && bp[2]);
        bool guaranteedIfIBid = mySecondChance || allOthersPassed || (startBidderSeat == 0);

        for (int s = 0; s < sims; s++) {
            var flat = new List<int>(flatBase);
            for (int i = flat.Count - 1; i > 0; i--) {
                int j = rng.Next(i + 1);
                int tmp = flat[i]; flat[i] = flat[j]; flat[j] = tmp;
            }

            int[] hBot = new int[15], hR = new int[15], hL = new int[15];
            for (int i = 0; i < 3 && i < flat.Count; i++) hBot[flat[i]]++;
            for (int i = 3; i < 20 && i < flat.Count; i++) hR[flat[i]]++;
            for (int i = 20; i < flat.Count; i++) hL[flat[i]]++;

            double scR, scL;
            double wR = BiddingHandLikelihood(hR, bc[1], bp[1], out scR);
            double wL = BiddingHandLikelihood(hL, bc[2], bp[2], out scL);
            double w = Math.Max(0.02, wR * wL);
            sumW += w;

            // Estimate probability I actually win the bid if I click "夺权" right now
            double pWinBid = 1.0;
            if (!guaranteedIfIBid) {
                // Any opponent who already bid 1 time (and didn't pass) retains a final 2nd-bid chance;
                // opponents who haven't spoken yet could also outbid/counter-bid.
                if (bc[2] >= 1 && !bp[2]) pWinBid *= (1.0 - SigmoidD((scL - (-2.3)) / 1.7));
                else if (!bp[2] && bc[2] == 0) pWinBid *= (1.0 - 0.55 * SigmoidD((scL - (-2.6)) / 1.8));
                if (bc[1] >= 1 && !bp[1]) pWinBid *= (1.0 - SigmoidD((scR - (-2.3)) / 1.7));
                else if (!bp[1] && bc[1] == 0) pWinBid *= (1.0 - 0.55 * SigmoidD((scR - (-2.6)) / 1.8));
            }
            wLockBid += w * pWinBid;

            // World A: I become Landlord
            int[] hMeBid = (int[])myHand17.Clone();
            for (int r = 0; r < 15; r++) hMeBid[r] += hBot[r];
            if (SimulateGame(new int[][] { hMeBid, (int[])hR.Clone(), (int[])hL.Clone() }, 0, 0, null, 0)) wBidWins += w;

            // World B: I pass -> currentBidLeader (or stronger non-passed opponent) gets bottom3 as Landlord
            int llSeat;
            if (currentBidLeader == 1 || currentBidLeader == 2) llSeat = currentBidLeader;
            else if (bp[1] && !bp[2]) llSeat = 2;
            else if (bp[2] && !bp[1]) llSeat = 1;
            else llSeat = (scL >= scR) ? 2 : 1;

            int[] hR2 = (int[])hR.Clone();
            int[] hL2 = (int[])hL.Clone();
            if (llSeat == 1) { for (int r = 0; r < 15; r++) hR2[r] += hBot[r]; }
            else { for (int r = 0; r < 15; r++) hL2[r] += hBot[r]; }
            if (SimulateGame(new int[][] { (int[])myHand17.Clone(), hR2, hL2 }, llSeat, llSeat, null, llSeat)) wPassWins += w;
        }

        double bidPct = Math.Round(wBidWins * 100.0 / sumW, 1);
        double passPct = Math.Round(wPassWins * 100.0 / sumW, 1);
        double lockPct = Math.Round(wLockBid * 100.0 / sumW, 0);

        int oppBidSum = bc[1] + bc[2];
        double threshold = (oppBidSum >= 2) ? 58.0 : (oppBidSum == 1 ? 54.0 : (allOthersPassed ? 48.0 : 51.0));
        bool recommendBid = (bidPct >= threshold);
        res.WinRatePct = recommendBid ? bidPct : passPct;
        res.AltWinRatePct = recommendBid ? passPct : bidPct;

        string lockTag = mySecondChance ? "二次锁死必成" : (allOthersPassed ? "两家皆弃必成" : (startBidderSeat == 0 ? "拥终审权" : ("约" + lockPct.ToString("F0") + "%抢成")));
        if (recommendBid && bidPct >= 58.0) {
            res.ReasonTag = "⚡ 强牌夺权";
            res.Headline = "✅ 强烈建议夺权（" + lockTag + "）";
        } else if (recommendBid) {
            res.ReasonTag = "⚡ 条件夺权";
            res.Headline = "✅ 建议夺权（" + lockTag + "）";
        } else {
            res.ReasonTag = (oppBidSum >= 1) ? "🛡 避强拓荒" : "🛡 稳健拓荒";
            res.Headline = "❌ 建议放弃（当拓荒者）";
        }

        string ctxL = bc[2] > 0 ? ("左抢×" + bc[2]) : (bp[2] ? "左弃" : "左未表态");
        string ctxR = bc[1] > 0 ? ("右抢×" + bc[1]) : (bp[1] ? "右弃" : "右未表态");
        res.Subline = string.Format("条件军阀 {0:F1}% vs 拓荒 {1:F1}% · {2}/{3} · {4}手",
            bidPct, passPct, ctxL, ctxR, myTurns);

        res.TopMoves.Add(new MoveAdvice { ActionText = "夺权（当军阀）", PatternText = lockTag, WinRatePct = bidPct, IsPass = false });
        res.TopMoves.Add(new MoveAdvice { ActionText = "放弃（当拓荒者）", PatternText = "不抢", WinRatePct = passPct, IsPass = true });

        sw.Stop();
        res.ElapsedMs = sw.ElapsedMilliseconds;
        return res;
    }

    // ============================================================
    // PUBLIC API 2: In-Game Real-Time Tactical Solver (对局出牌求解 - PIMC)
    // ============================================================
    public static SolverAdviceResult SolveTurn(
        int[] myHand,
        int[] unknownPool,
        int[] unplayedBottom,
        int landlordSeat,      // 0=Me, 1=Right, 2=Left
        int leaderSeat,        // 0=Me (Free lead), 1=Right, 2=Left
        int[] tablePlayCounts, // Cards to beat (empty if Free lead)
        int rightCardCount,
        int leftCardCount,
        int numSims,
        bool forceNoPlayBanner = false) {

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = new SolverAdviceResult { Mode = "PLAY", Simulations = numSims };

        int myTot = TotalCount(myHand);
        if (myTot == 0) {
            res.Mode = "IDLE";
            res.WinRatePct = 100.0;
            res.Headline = "已出完手牌！";
            res.Subline = "本局结束";
            res.ReasonTag = "🏆 胜利";
            sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
            return res;
        }

        int myTurns; double myBaseScore;
        EvaluateHand(myHand, out myTurns, out myBaseScore);
        res.EstimatedTurns = myTurns;

        bool hasTableCards = (leaderSeat != 0 && tablePlayCounts != null && TotalCount(tablePlayCounts) > 0);
        DdzMove prevMove = hasTableCards ? ParsePlayedCards(tablePlayCounts) : DdzMove.CreatePass();

        // CRITICAL GUARD: Never fall back to Free Lead when table cards are partially/invalidly parsed!
        if (hasTableCards && !prevMove.IsValid && !forceNoPlayBanner) {
            res.Mode = "WAIT";
            res.WinRatePct = -1.0;
            res.ReasonTag = "⏳ 牌型待补全";
            res.Headline = "等待桌面牌面识别完整...";
            res.Subline = string.Format("当前识别到 {0}[{1}] 疑似漏张，暂不误推自由先手",
                (leaderSeat == 2 ? "左家" : "右家"), prevMove.ToDisplayString());
            sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
            return res;
        }

        bool isLead = (!hasTableCards && !forceNoPlayBanner);
        List<DdzMove> allMoves = forceNoPlayBanner
            ? new List<DdzMove> { DdzMove.CreatePass() }
            : GenerateMoves(myHand, prevMove);

        // 1. Immediate 1-move win check (never when "无牌可出" banner is visible)
        if (!forceNoPlayBanner) {
            foreach (var m in allMoves) {
                if (m.TotalCards == myTot) {
                    res.WinRatePct = 100.0;
                    res.Headline = "🏆 必胜出牌：" + m.ToDisplayString();
                    res.ReasonTag = "🏆 一手致胜";
                    res.Subline = "直接走完获胜！（" + m.PatternLabel() + "）";
                    res.TopMoves.Add(new MoveAdvice { ActionText = m.ToDisplayString(), PatternText = m.PatternLabel(), WinRatePct = 100.0 });
                    sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
                    return res;
                }
            }
        }

        // 2. Only Pass is legal (无牌可压)
        if (allMoves.Count == 1 && allMoves[0].Type == MoveType.Pass) {
            DdzMove detPrev = hasTableCards ? prevMove : new DdzMove { Type = MoveType.Rocket, MainRank = 14, TotalCards = 2, IsValid = true };
            var detPass = EvaluateDeterministicOutcome(myHand, allMoves[0], detPrev, leaderSeat, landlordSeat, leftCardCount, rightCardCount, unknownPool, unplayedBottom);
            double wr;
            if (detPass.IsCertain) {
                wr = detPass.WinRatePct;
            } else {
                int passWins = 0;
                var rngP = new Random(42 + myTot * 13 + rightCardCount * 7 + leftCardCount * 3);
                int pSims = Math.Max(45, numSims);
                for (int s = 0; s < pSims; s++) {
                    int[] hR, hL;
                    SampleOpponentHands(unknownPool, rightCardCount, leftCardCount, landlordSeat, unplayedBottom, rngP, out hR, out hL);
                    int[] hMe = (int[])myHand.Clone();
                    if (SimulateGame(new int[][] { hMe, hR, hL }, NextSeat(0), leaderSeat, prevMove.IsValid ? prevMove : null, landlordSeat)) passWins++;
                }
                wr = Math.Round(passWins * 100.0 / pSims, 1);
            }
            res.WinRatePct = wr;
            res.ReasonTag = detPass.IsCertain ? detPass.Tag : "⏭ 无牌可压";
            res.Headline = "推荐：放弃不出 (PASS)";
            string who = (leaderSeat == 2) ? "左家" : (leaderSeat == 1 ? "右家" : "对手");
            string cardTxt = hasTableCards ? ("[" + prevMove.ToDisplayString() + "]") : "";
            string noteSuffix = string.IsNullOrEmpty(detPass.Note) ? (" · 预计剩余 " + myTurns + " 手") : (" · " + detPass.Note);
            res.Subline = string.Format("当前无牌压过 {0}{1}{2}", who, cardTxt, noteSuffix);
            res.TopMoves.Add(new MoveAdvice { ActionText = "放弃不出 (PASS)", PatternText = "过牌", WinRatePct = wr, IsPass = true, ForceNote = detPass.Note });
            sw.Stop(); res.ElapsedMs = sw.ElapsedMilliseconds;
            return res;
        }

        // 3. Pre-rank moves and keep top 12 diverse candidates
        var scored = new List<Tuple<DdzMove, double>>();
        foreach (var m in allMoves) {
            if (m.Type == MoveType.Pass) {
                scored.Add(Tuple.Create(m, myBaseScore + 50.0));
                continue;
            }
            ApplyMove(myHand, m);
            int at; double asc;
            EvaluateHand(myHand, out at, out asc);
            UndoMove(myHand, m);
            double bonus = (myTurns - at) * 1.4 + m.TotalCards * 0.25 - m.MainRank * 0.08;
            if (m.Type == MoveType.Bomb || m.Type == MoveType.Rocket) bonus += 2.0;
            scored.Add(Tuple.Create(m, asc + bonus));
        }
        scored.Sort((a, b) => b.Item2.CompareTo(a.Item2));

        var candidates = new List<DdzMove>();
        var seenTypes = new HashSet<string>();
        foreach (var item in scored) {
            string key = item.Item1.Type + ":" + item.Item1.MainRank + ":" + item.Item1.TotalCards;
            if (seenTypes.Contains(key)) continue;
            seenTypes.Add(key);
            candidates.Add(item.Item1);
            if (candidates.Count >= 12) break;
        }

        int sims = Math.Max(40, numSims);
        var rng = new Random(9973 + myTot * 19 + rightCardCount * 11 + leftCardCount * 5 + (int)prevMove.Type * 3);
        int[][] sampledR = new int[sims][];
        int[][] sampledL = new int[sims][];
        for (int s = 0; s < sims; s++) {
            SampleOpponentHands(unknownPool, rightCardCount, leftCardCount, landlordSeat, unplayedBottom, rng, out sampledR[s], out sampledL[s]);
        }

        var moveResults = new List<MoveAdvice>();
        foreach (var cand in candidates) {
            var det = EvaluateDeterministicOutcome(myHand, cand, prevMove, leaderSeat, landlordSeat, leftCardCount, rightCardCount, unknownPool, unplayedBottom);
            double pct;
            if (det.IsCertain) {
                pct = det.WinRatePct;
            } else {
                int wins = 0;
                for (int s = 0; s < sims; s++) {
                    int[] hMe = (int[])myHand.Clone();
                    int[] hR = (int[])sampledR[s].Clone();
                    int[] hL = (int[])sampledL[s].Clone();

                    int nextLeader;
                    DdzMove nextTablePlay;
                    if (cand.Type == MoveType.Pass) {
                        nextLeader = leaderSeat;
                        nextTablePlay = prevMove;
                    } else {
                        ApplyMove(hMe, cand);
                        nextLeader = 0;
                        nextTablePlay = cand;
                    }

                    // Clockwise: after Me (0), Left (2) plays next!
                    if (SimulateGame(new int[][] { hMe, hR, hL }, NextSeat(0), nextLeader, nextTablePlay, landlordSeat)) wins++;
                }
                pct = Math.Min(det.MaxCapPct, Math.Round(wins * 100.0 / sims, 1));
            }
            moveResults.Add(new MoveAdvice {
                ActionText = cand.ToDisplayString(),
                PatternText = cand.PatternLabel(),
                WinRatePct = pct,
                IsPass = (cand.Type == MoveType.Pass),
                ForceNote = det.Note
            });
        }

        moveResults.Sort((a, b) => {
            int cmp = b.WinRatePct.CompareTo(a.WinRatePct);
            if (cmp != 0) return cmp;
            return a.IsPass.CompareTo(b.IsPass);
        });

        var bestM = moveResults[0];
        res.WinRatePct = bestM.WinRatePct;
        res.TopMoves = moveResults.Take(3).ToList();

        bool mateLead = (!isLead && landlordSeat != 0 && leaderSeat != landlordSeat);
        if (bestM.WinRatePct <= 0.0 && !string.IsNullOrEmpty(bestM.ForceNote)) {
            res.ReasonTag = "💀 确定必败";
            res.Headline = bestM.IsPass ? "推荐：放弃不出 (PASS)" : ("推荐出：" + bestM.ActionText);
        } else if (bestM.WinRatePct >= 100.0 && !string.IsNullOrEmpty(bestM.ForceNote)) {
            res.ReasonTag = bestM.IsPass ? "🏆 放队友必胜" : "🏆 必胜出牌";
            res.Headline = bestM.IsPass ? "推荐：放弃不出 (PASS)" : ("🏆 必胜出牌：" + bestM.ActionText);
        } else if (bestM.IsPass) {
            res.ReasonTag = mateLead ? "🛡 队友控场" : "⏸ 战略过牌";
            res.Headline = "推荐：放弃不出 (PASS)";
        } else {
            res.ReasonTag = isLead ? "🎯 主动出牌" : (mateLead ? "⚡ 接管牌权" : "⚔ 压制对手");
            res.Headline = "推荐出：" + bestM.ActionText;
        }

        string ctx = isLead
            ? "自由先手"
            : string.Format("压 {0}[{1}]", (leaderSeat == 2 ? "左家" : "右家"), prevMove.ToDisplayString());

        if (moveResults.Count >= 2) {
            var alt = moveResults[1];
            res.AltWinRatePct = alt.WinRatePct;
            res.Subline = string.Format("({0}) · 备选：{1} ({2:F1}%) · {3}",
                bestM.PatternText, alt.ActionText, alt.WinRatePct, ctx);
        } else {
            res.Subline = string.Format("({0}) · {1} · 预计 {2} 手", bestM.PatternText, ctx, myTurns);
        }

        sw.Stop();
        res.ElapsedMs = sw.ElapsedMilliseconds;
        return res;
    }
}
