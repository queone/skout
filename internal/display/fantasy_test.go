package display

import (
	"os"
	"strings"
	"testing"

	"github.com/queone/skout/internal/domain"
	"github.com/queone/skout/internal/store"
	"github.com/queone/skout/internal/terminal"
)

func sampleFantasyPlayers() []domain.StoredFantasyPlayer {
	yahooHitter, yahooPitcher := int64(1), int64(2)
	rankHitter, rankPitcher := int64(5), int64(8)
	owner, of, sp := "Operators", "OF", "SP"
	xwoba, velo := .360, 96.5
	return []domain.StoredFantasyPlayer{
		{YahooPlayerID: &yahooHitter, Name: "Ada Hitter", Team: "NYY", Role: "B", Positions: "OF,Util", Hand: "R", Rank: &rankHitter, Owner: &owner, Slot: &of, Batting: [7]float64{100, .350, 20, 5, 18, 3, .280}, HittingAdvanced: [8]*float64{&xwoba}},
		{YahooPlayerID: &yahooPitcher, Name: "Ace Pitcher", Team: "BOS", Role: "P", Positions: "SP,P", Hand: "L", Rank: &rankPitcher, Owner: &owner, Slot: &sp, Pitching: [7]float64{60, 6, 5, 0, 70, 3.20, 1.10}, PitchingAdvanced: [6]*float64{&velo}},
	}
}

func TestFantasyDisplayGoldensAndSemanticWidths(t *testing.T) {
	t.Parallel()
	players := sampleFantasyPlayers()
	teams := []store.StoredFantasyTeam{{TeamKey: "t.1", Name: "Operators", Rank: 1, Wins: 4, Losses: 2, FAABBalance: 65, WaiverPriority: 2, Moves: 7}}
	category := []store.StoredFantasyCategory{{StatID: 7, Abbreviation: "R", Sequence: 1}}
	team := domain.MatchupTeam{Name: "Operators", Stats: map[string]string{"7": "5"}}
	tests := []struct{ name, path, output string }{
		{"Roster", "testdata/fantasy/roster.txt", RenderFantasyPlayers("Operators", players, terminal.Plain)},
		{"LeagueTotals", "testdata/fantasy/league-totals.txt", RenderLeagueTotals(teams, players, terminal.Plain)},
		{"WeeklyTotals", "testdata/fantasy/weekly-totals.txt", RenderWeeklyTotals("Operators", "WEEK 7", team, category, false, terminal.Plain)},
		{"HitterPool", "testdata/fantasy/hitter-pool.txt", RenderFantasyPlayers("HITTERS", players[:1], terminal.Plain)},
		{"PitcherPool", "testdata/fantasy/pitcher-pool.txt", RenderFantasyPlayers("PITCHERS", players[1:], terminal.Plain)},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) { assertDisplayGolden(t, test.path, test.output) })
	}
	plain := RenderFantasyPlayers("Operators", players, terminal.Plain)
	colored := RenderFantasyPlayers("Operators", players, terminal.Color)
	if strings.Contains(strings.Split(plain, "\n")[1], "OWNER") || terminal.VisibleWidth(strings.Split(plain, "\n")[1]) != terminal.VisibleWidth(strings.Split(colored, "\n")[1]) {
		t.Fatalf("plain=%q colored=%q", plain, colored)
	}
	if FantasyPositions("C,1B,2B,3B,SS,OF,Util", false) != "All  " || FantasyPositions("SP,RP,P", true) != "PR1  " {
		t.Fatalf("position compression changed: %q %q", FantasyPositions("C,1B,2B,3B,SS,OF,Util", false), FantasyPositions("SP,RP,P", true))
	}
}

func TestFantasyDisplayFixesForPositionsOwnerAndInjuredPool(t *testing.T) {
	t.Parallel()
	for value, want := range map[string]string{"SS,IL": "SS", "SP,IL15": "SP", "OF,NA": "OF", "IL10": "IL10"} {
		if got := strings.TrimSpace(FantasyPositions(value, false)); got != want {
			t.Fatalf("positions %q=%q want %q", value, got, want)
		}
	}
	players := sampleFantasyPlayers()
	players[0].Owner = nil
	pool := RenderFantasyPlayers("HITTERS", players[:1], terminal.Color)
	if !strings.Contains(pool, "\x1b[38;5;34m<available>") {
		t.Fatalf("available owner is not green: %q", pool)
	}
	plain := RenderFantasyPlayers("HITTERS", players[:1], terminal.Plain)
	if !strings.Contains(plain, "<available>") || strings.Contains(plain, "\x1b[") {
		t.Fatalf("plain pool=%q", plain)
	}
	players[1].Owner = nil
	players[1].Status = "IL15"
	injured := RenderFantasyPlayers("PITCHERS", players[1:], terminal.Color)
	if !strings.Contains(injured, "\x1b[38;5;100m") || strings.Contains(injured, "\x1b[38;5;245m") {
		t.Fatalf("injured pool row is not wholly yellow: %q", injured)
	}
}

func TestPoolRowsMuteNonCategoryStatsAndKeepCategoriesPlain(t *testing.T) {
	t.Parallel()
	players := sampleFantasyPlayers()
	hitters := RenderFantasyPlayers("HITTERS", players[:1], terminal.Color)
	if !strings.Contains(hitters, "\x1b[38;5;245m  .360      —       —       —       —       —      —    100   .350      —\x1b[0m   20    5    18     3   .280  ") {
		t.Fatalf("hitter pool did not mute the profile block or muted the categories: %q", hitters)
	}
	pitchers := RenderFantasyPlayers("PITCHERS", players[1:], terminal.Color)
	if !strings.Contains(pitchers, "\x1b[38;5;245m 96.5       —       —       —       —       —   60.0     6\x1b[0m    5    0    70   3.20   1.10  ") {
		t.Fatalf("pitcher pool did not mute the workload block or muted the categories: %q", pitchers)
	}
	full := 100.0
	players[0].HittingAdvanced[2], players[1].PitchingAdvanced[3] = &full, &full
	hitterLines := strings.Split(RenderFantasyPlayers("HITTERS", players[:1], terminal.Plain), "\n")
	pitcherLines := strings.Split(RenderFantasyPlayers("PITCHERS", players[1:], terminal.Plain), "\n")
	statsWidth := func(line, marker string) int { return terminal.VisibleWidth(strings.Split(line, marker)[0]) }
	if !strings.Contains(hitterLines[1], "  100.0%  ") || !strings.Contains(pitcherLines[1], "  100.0%  ") || statsWidth(hitterLines[0], "  OWNER") != statsWidth(hitterLines[1], "  Operators") || statsWidth(pitcherLines[0], "  OWNER") != statsWidth(pitcherLines[1], "  Operators") {
		t.Fatalf("a full percentage broke the column widths:\n%s\n%s\n%s\n%s", hitterLines[0], hitterLines[1], pitcherLines[0], pitcherLines[1])
	}
}

func TestLineupMarkerStaysStyledWhenTheStatusStartsWithIt(t *testing.T) {
	t.Parallel()
	indicator := domain.GameIndicator{Kind: domain.GameIndicatorStartingPitcher}
	leading := fantasyIndicator(fantasyFit("●", 17), indicator, false, terminal.Color)
	if !strings.HasPrefix(leading, "\x1b[38;5;46m●") {
		t.Fatalf("leading marker is not green: %q", leading)
	}
	embedded := fantasyIndicator(fantasyFit("7:40p ● v MIA", 17), indicator, false, terminal.Color)
	if !strings.Contains(embedded, "\x1b[38;5;46m●") {
		t.Fatalf("embedded marker is not green: %q", embedded)
	}
	plain := fantasyIndicator(fantasyFit("●", 17), indicator, false, terminal.Plain)
	if strings.Contains(plain, "\x1b[") {
		t.Fatalf("plain marker is styled: %q", plain)
	}
}

func TestLeagueTotalsBoldCategoryValuesAndDimContext(t *testing.T) {
	t.Parallel()
	teams := []store.StoredFantasyTeam{{TeamKey: "mlb.l.1.t.1", Name: "Operators", Rank: 1, Wins: 121, Losses: 88, Ties: 11}}
	colored := RenderLeagueTotals(teams, sampleFantasyPlayers(), terminal.Color)
	if !strings.Contains(colored, "\x1b[1m") || !strings.Contains(colored, "\x1b[38;5;245m") {
		t.Fatalf("totals lack bold categories or dim context: %q", colored)
	}
	plain := RenderLeagueTotals(teams, nil, terminal.Plain)
	if !strings.Contains(plain, "   1   121-88-11") {
		t.Fatalf("double-digit WLT misaligned: %q", plain)
	}
}

func TestArchivedNoticeLabelsFrozenSeasons(t *testing.T) {
	t.Parallel()
	plain := ArchivedNotice(2026, terminal.Plain)
	if plain != "ARCHIVED — season 2026 data frozen at season end.\n" {
		t.Fatalf("plain=%q", plain)
	}
	colored := ArchivedNotice(2026, terminal.Color)
	if !strings.Contains(colored, "\x1b[") || !strings.HasSuffix(colored, "\n") || !strings.Contains(colored, "season 2026") {
		t.Fatalf("colored=%q", colored)
	}
}

func TestFantasyLineupIndicatorsRespectSubduedRosterRows(t *testing.T) {
	t.Parallel()
	base := sampleFantasyPlayers()[0]
	activeSlot, benchSlot, injuredSlot := "OF", "BN", "IL"
	active := base
	active.Name, active.Slot, active.GameStatus = "Active Hitter", &activeSlot, "7:05p 2 v BOS"
	active.GameIndicator = domain.GameIndicator{Kind: domain.GameIndicatorBattingOrder, Order: 2}
	bench := base
	bench.Name, bench.Slot, bench.GameStatus = "Bench Hitter", &benchSlot, "7:05p ● v BOS"
	bench.GameIndicator = domain.GameIndicator{Kind: domain.GameIndicatorOutOfLineup}
	injuredSlotPlayer := base
	injuredSlotPlayer.Name, injuredSlotPlayer.Slot, injuredSlotPlayer.GameStatus = "IL Slot Hitter", &injuredSlot, "7:05p 3 v BOS"
	injuredSlotPlayer.GameIndicator = domain.GameIndicator{Kind: domain.GameIndicatorBattingOrder, Order: 3}
	injuredStatusPlayer := base
	injuredStatusPlayer.Name, injuredStatusPlayer.Slot, injuredStatusPlayer.Status = "IL Status Hitter", &activeSlot, "IL10 ● v BOS"
	injuredStatusPlayer.GameIndicator = domain.GameIndicator{Kind: domain.GameIndicatorOutOfLineup}
	players := []domain.StoredFantasyPlayer{active, bench, injuredSlotPlayer, injuredStatusPlayer}

	plain := RenderFantasyPlayers("Operators", players, terminal.Plain)
	colored := RenderFantasyPlayers("Operators", players, terminal.Color)
	for _, want := range []string{
		"7:05p \x1b[38;5;46m2\x1b[0m v BOS",
		"7:05p \x1b[38;5;124m●\x1b[38;5;245m v BOS",
		"7:05p \x1b[38;5;34m3\x1b[38;5;245m v BOS",
		"IL10 \x1b[38;5;124m●\x1b[38;5;245m v BOS",
	} {
		if !strings.Contains(colored, want) {
			t.Errorf("colored roster missing %q: %q", want, colored)
		}
	}
	plainLines, coloredLines := strings.Split(plain, "\n"), strings.Split(colored, "\n")
	if len(plainLines) != len(coloredLines) {
		t.Fatalf("plain lines=%d colored lines=%d", len(plainLines), len(coloredLines))
	}
	for index := range plainLines {
		if terminal.VisibleWidth(plainLines[index]) != terminal.VisibleWidth(coloredLines[index]) {
			t.Errorf("line %d width differs: plain=%q colored=%q", index, plainLines[index], coloredLines[index])
		}
	}
}

func TestFantasyDetailGoldensMissingValuesAndStaleLabels(t *testing.T) {
	t.Parallel()
	players := sampleFantasyPlayers()
	logs := []domain.PlayerGameLog{{Date: "2026-08-24", GameID: 1, Opponent: "@BOS", BattingOrder: 4, Line: "H 2 AB 4 R 1 HR 1 RBI 2 SB 0 AVG .500"}}
	hitter := RenderPlayerDetail(players[0], logs, &domain.HitterAverage{PlateAppearances: 600, OnBasePercentage: .350, OnBasePlusSlugging: .800, Runs: 90, HomeRuns: 25, RunsBattedIn: 80, StolenBases: 10, BattingAverage: .275}, "NEXT20PA", true, "2026-08-25", terminal.Plain)
	pitcher := RenderPlayerDetail(players[1], []domain.PlayerGameLog{{Date: "2026-08-24", GameID: 2, Opponent: "v TB", Line: "IP 6.0 W 1 SV 0 K 7 ERA 3.00 WHIP 1.00"}}, nil, "", false, "2026-08-25", terminal.Plain)
	assertDisplayGolden(t, "testdata/fantasy/hitter-detail.txt", hitter)
	assertDisplayGolden(t, "testdata/fantasy/pitcher-detail.txt", pitcher)
	if !strings.Contains(hitter, "GAME LOG data may be stale") || !strings.Contains(hitter, "—") || strings.Contains(pitcher, "AVG162G") {
		t.Fatalf("hitter=%q pitcher=%q", hitter, pitcher)
	}
}

func assertDisplayGolden(t *testing.T, path, output string) {
	t.Helper()
	want, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if output != string(want) {
		t.Fatalf("%s differs\nGOT:\n%s\nWANT:\n%s", path, output, want)
	}
}
