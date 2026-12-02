"""Analysis and serving outputs: answer Q1-Q3 from the mart layer.

Reads the mart views created by sql/40_analysis_views.sql and writes
  outputs/tables/*.csv      result tables (also the "table view" of each chart)
  outputs/figures/*.png     charts for the report and slides
  outputs/key_findings.md   every number quoted in the findings, computed here

Usage:  python -m pipeline.analysis
"""
from __future__ import annotations

from datetime import datetime, timezone

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import matplotlib.ticker as mtick  # noqa: E402
import matplotlib.dates as mdates  # noqa: E402
import pandas as pd  # noqa: E402

from . import config  # noqa: E402
from .db import Database  # noqa: E402

# Validated categorical slots (dataviz reference palette, light mode) + neutrals.
BLUE, ORANGE, AQUA = "#257de0", "#f47230", "#00b894"
GREY = "#b8b8b8"
TEXT, TEXT_2, GRID = "#191919", "#666666", "#e6e6e6"

TABLE_QUERIES = {
    "pool_summary": "SELECT * FROM mart.v_pool_summary",
    "quality_log": "SELECT source, layer, check_name, severity, affected_rows, handling FROM ops.v_quality_latest",
    "q1_lowest_rent_counties": "SELECT * FROM mart.v_q1_lowest_rent_counties",
    "q1_rent_change_summary": "SELECT * FROM mart.v_q1_rent_change_summary",
    "q1_monthly_trend": "SELECT * FROM mart.v_q1_monthly_trend",
    "q2_cheap_rent_vs_affordability": "SELECT * FROM mart.v_q2_cheap_rent_vs_affordability",
    "q2_summary": "SELECT * FROM mart.v_q2_summary",
    "q3_quadrant_summary": "SELECT * FROM mart.v_q3_quadrant_summary",
    "q3_shortlist": "SELECT * FROM mart.v_q3_shortlist",
    "q3_summary": "SELECT * FROM mart.v_q3_summary",
    "county_affordability_2024": "SELECT * FROM mart.county_affordability_2024 ORDER BY fips",
}


def _style(ax, title: str, xlabel: str, ylabel: str) -> None:
    ax.set_title(title, loc="left", fontsize=12, color=TEXT, pad=10, fontweight="bold")
    ax.set_xlabel(xlabel, color=TEXT_2, fontsize=9.5)
    ax.set_ylabel(ylabel, color=TEXT_2, fontsize=9.5)
    ax.tick_params(colors=TEXT_2, labelsize=8.5, length=0)
    ax.grid(True, color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color("#cccccc")


def _note(fig, text: str) -> None:
    fig.text(0.01, -0.03, text, fontsize=7.5, color=TEXT_2, ha="left", va="top")


def _save(fig, name: str) -> str:
    path = config.FIGURE_DIR / name
    fig.savefig(path, dpi=200, bbox_inches="tight", facecolor="white")
    plt.close(fig)
    return path.name


def figure_q1_trend(trend: pd.DataFrame) -> str:
    labels = pd.to_datetime(trend["month"]).dt.strftime("%b").tolist()
    x = list(range(len(trend)))
    fig, ax = plt.subplots(figsize=(7.5, 4.2))
    ax.plot(x, trend["median_zori_all_pool"], color=BLUE, linewidth=2, marker="o", markersize=4,
            label="All 739 study counties")
    ax.plot(x, trend["median_zori_25_cheapest"], color=ORANGE, linewidth=2, marker="o", markersize=4,
            label="25 lowest-rent counties")
    for series in ("median_zori_all_pool", "median_zori_25_cheapest"):
        first, last = trend[series].iloc[0], trend[series].iloc[-1]
        ax.annotate(f"${last:,.0f}  ({100 * (last / first - 1):+.1f}% vs Jan)", (x[-1], last),
                    xytext=(6, 0), textcoords="offset points", va="center", fontsize=8.5, color=TEXT)
    ax.set_xticks(x, labels)
    ax.yaxis.set_major_formatter(mtick.StrMethodFormatter("${x:,.0f}"))
    ax.set_ylim(0, max(trend["median_zori_all_pool"]) * 1.15)
    _style(ax, "Q1  Median Zillow asking rent by month, 2024", "", "Median monthly ZORI (USD)")
    ax.legend(frameon=False, fontsize=8.5, loc="lower left")
    _note(fig, "Source: Zillow ZORI (smoothed, all homes + multifamily). Counties with all 12 months of 2024 in the study pool.")
    return _save(fig, "q1_monthly_rent_trend_2024.png")


def figure_q1_change(pool: pd.DataFrame, median_change: float) -> str:
    fig, ax = plt.subplots(figsize=(7.5, 4.0))
    values = pool["zori_change_pct_2024"].astype(float)
    bins = [b / 2 for b in range(int(values.min() * 2) - 1, int(values.max() * 2) + 2)]
    ax.hist(values, bins=bins, color=BLUE, edgecolor="white", linewidth=1)
    ax.axvline(0, color=TEXT_2, linewidth=1)
    ax.axvline(median_change, color=TEXT, linewidth=1.2, linestyle="--")
    top = ax.get_ylim()[1]
    ax.set_ylim(0, top * 1.12)
    ax.annotate(f"median {median_change:+.1f}%", (median_change, top * 1.04),
                xytext=(5, 0), textcoords="offset points", fontsize=8.5, color=TEXT)
    ax.xaxis.set_major_locator(mtick.MultipleLocator(2))
    ax.xaxis.set_major_formatter(mtick.PercentFormatter(decimals=0))
    _style(ax, "Q1  Change in asking rent, January to December 2024",
           "Change in monthly ZORI, Jan -> Dec 2024", "Number of counties")
    _note(fig, "Each bar counts study-pool counties (n = 739) in a 0.5-point band of rent change.")
    return _save(fig, "q1_rent_change_distribution_2024.png")


def figure_q2(pool: pd.DataFrame) -> str:
    cheap = pool["rent_rank"] <= 100
    median_ratio = pool["rent_to_renter_income_pct"].median()
    cheap_not_aff = cheap & (pool["rent_to_renter_income_pct"] > median_ratio)
    cheap_aff = cheap & ~cheap_not_aff
    fig, ax = plt.subplots(figsize=(7.5, 4.8))
    ax.scatter(pool.loc[~cheap, "zori_mean_2024"], pool.loc[~cheap, "rent_to_renter_income_pct"],
               s=14, color=GREY, alpha=0.7, linewidths=0, label="Other study counties")
    ax.scatter(pool.loc[cheap_aff, "zori_mean_2024"], pool.loc[cheap_aff, "rent_to_renter_income_pct"],
               s=26, color=BLUE, edgecolors="white", linewidths=0.8,
               label=f"100 lowest-rent counties, ratio at/below pool median ({int(cheap_aff.sum())})")
    ax.scatter(pool.loc[cheap_not_aff, "zori_mean_2024"], pool.loc[cheap_not_aff, "rent_to_renter_income_pct"],
               s=26, color=ORANGE, edgecolors="white", linewidths=0.8,
               label=f"100 lowest-rent counties, ratio above pool median ({int(cheap_not_aff.sum())})")
    ax.axhline(30, color=TEXT_2, linewidth=1, linestyle="--")
    ax.annotate("30% of income", (ax.get_xlim()[1], 30), xytext=(-4, 4), textcoords="offset points",
                ha="right", fontsize=8, color=TEXT_2)
    for _, row in pool[cheap_not_aff].nlargest(1, "rent_to_renter_income_pct").iterrows():
        ax.annotate(f"{row['county_name']}, {row['state_abbr']}", (row["zori_mean_2024"], row["rent_to_renter_income_pct"]),
                    xytext=(6, 2), textcoords="offset points", fontsize=7.5, color=TEXT)
    ax.xaxis.set_major_formatter(mtick.StrMethodFormatter("${x:,.0f}"))
    ax.yaxis.set_major_formatter(mtick.PercentFormatter(decimals=0))
    _style(ax, "Q2  Lower rent does not always mean more affordable",
           "Mean monthly Zillow asking rent, 2024", "12 x asking rent / median renter income")
    ax.legend(frameon=False, fontsize=7.8, loc="upper left")
    _note(fig, "Sources: Zillow ZORI 2024; ACS 2024 1-year B25119 (median income of renter households). n = 739 counties.")
    return _save(fig, "q2_rent_vs_rent_to_income.png")


def figure_q3(pool: pd.DataFrame, shortlist: pd.DataFrame) -> str:
    in_short = pool["fips"].isin(shortlist["fips"])
    med_ratio = pool["rent_to_renter_income_pct"].median()
    med_unemp = pool["unemployment_rate_pct"].median()
    fig, ax = plt.subplots(figsize=(7.5, 5.0))
    ax.scatter(pool.loc[~in_short, "rent_to_renter_income_pct"], pool.loc[~in_short, "unemployment_rate_pct"],
               s=14, color=GREY, alpha=0.7, linewidths=0, label="Other study counties")
    ax.scatter(pool.loc[in_short, "rent_to_renter_income_pct"], pool.loc[in_short, "unemployment_rate_pct"],
               s=30, color=BLUE, edgecolors="white", linewidths=0.8, label="25-county shortlist")
    ax.axvline(med_ratio, color=TEXT_2, linewidth=1, linestyle="--")
    ax.axhline(med_unemp, color=TEXT_2, linewidth=1, linestyle="--")
    ax.text(med_ratio, ax.get_ylim()[1], f" median {med_ratio:.1f}%", fontsize=7.5, color=TEXT_2, va="top")
    ax.text(ax.get_xlim()[1], med_unemp, f"median {med_unemp:.1f}% ", fontsize=7.5, color=TEXT_2,
            ha="right", va="bottom")
    ax.set_ylim(0, ax.get_ylim()[1])
    x_lo, x_hi = ax.get_xlim()
    y_hi = ax.get_ylim()[1]
    ax.text(x_lo + 0.5, 0.25, "A: affordable, low unemployment", fontsize=7.8, color=TEXT, va="bottom")
    ax.text(x_lo + 0.5, y_hi * 0.97, "B: affordable,\nhigh unemployment", fontsize=7.8, color=TEXT_2, va="top")
    ax.text(x_hi - 0.5, 0.25, "C: less affordable, low unemployment", fontsize=7.8, color=TEXT_2,
            ha="right", va="bottom")
    best = shortlist.iloc[0]
    ax.annotate(f"#1 {best['county_name']}, {best['state_abbr']}",
                (best["rent_to_renter_income_pct"], best["unemployment_rate_pct"]),
                xytext=(med_ratio + 4, 1.0), textcoords="data", fontsize=7.5, color=TEXT, va="center",
                arrowprops={"arrowstyle": "-", "color": TEXT_2, "linewidth": 0.8})
    ax.yaxis.set_major_locator(mtick.MultipleLocator(2))
    ax.xaxis.set_major_formatter(mtick.PercentFormatter(decimals=0))
    ax.yaxis.set_major_formatter(mtick.PercentFormatter(decimals=0))
    _style(ax, "Q3  Rent burden vs unemployment, 2024",
           "12 x asking rent / median renter income", "Unemployment rate (BLS LAUS annual average)")
    ax.legend(frameon=False, fontsize=8, loc="upper right")
    _note(fig, "Dashed lines = pool medians. Shortlist = top 25 balance scores among counties with reliable ACS estimates (CV <= 0.15).")
    return _save(fig, "q3_rent_burden_vs_unemployment.png")


def main() -> None:
    config.TABLE_DIR.mkdir(parents=True, exist_ok=True)
    config.FIGURE_DIR.mkdir(parents=True, exist_ok=True)
    with Database() as db:
        tables = {name: db.query(sql) for name, sql in TABLE_QUERIES.items()}
    for name, frame in tables.items():
        frame.to_csv(config.TABLE_DIR / f"{name}.csv", index=False)
        print(f"  outputs/tables/{name}.csv ({len(frame)} rows)")

    pool = tables["county_affordability_2024"]
    summary = tables["pool_summary"].iloc[0]
    q1 = tables["q1_rent_change_summary"].iloc[0]
    q2 = tables["q2_summary"].iloc[0]
    q3 = tables["q3_summary"].iloc[0]
    shortlist = tables["q3_shortlist"]
    lowest = tables["q1_lowest_rent_counties"]
    quadrants = tables["q3_quadrant_summary"]

    # Spearman (rank) correlations use average ranks for ties (pandas), so they are computed here.
    spearman = {
        "rent_vs_ratio": pool["zori_mean_2024"].corr(pool["rent_to_renter_income_pct"], method="spearman"),
        "ratio_vs_unemployment": pool["rent_to_renter_income_pct"].corr(pool["unemployment_rate_pct"], method="spearman"),
        "rent_vs_unemployment": pool["zori_mean_2024"].corr(pool["unemployment_rate_pct"], method="spearman"),
        "ratio_vs_acs_burden": pool["rent_to_renter_income_pct"].corr(pool["acs_rent_pct_income_median"], method="spearman"),
    }
    pd.DataFrame([{"pair": k, "spearman_rho": round(v, 3)} for k, v in spearman.items()]).to_csv(
        config.TABLE_DIR / "spearman_correlations.csv", index=False)

    figures = [
        figure_q1_trend(tables["q1_monthly_trend"]),
        figure_q1_change(pool, float(q1["change_median"])),
        figure_q2(pool),
        figure_q3(pool, shortlist),
    ]
    for f in figures:
        print(f"  outputs/figures/{f}")

    premium = pool["market_premium_over_acs_rent_pct"].median()
    cheapest = lowest.iloc[0]
    top = shortlist.head(5)
    quad_a = quadrants[quadrants["quadrant"].str.startswith("A")].iloc[0]
    quad_d = quadrants[quadrants["quadrant"].str.startswith("D")].iloc[0]
    lines = [
        "# Key findings (generated by pipeline/analysis.py)",
        "",
        f"_Generated {datetime.now(timezone.utc):%Y-%m-%d %H:%M} UTC from mart.county_affordability_2024. "
        "Every number below is computed by the pipeline; re-run to refresh._",
        "",
        "## Study pool",
        f"- {int(summary['counties'])} counties across {int(summary['states_incl_dc'])} states/DC have a complete 2024 "
        "Zillow rent series, ACS 2024 renter income and a BLS 2024 unemployment rate.",
        f"- Median mean monthly asking rent: ${summary['median_zori_2024']:,.0f}; median renter household income: "
        f"${summary['median_renter_income']:,.0f}; median unemployment rate: {summary['median_unemployment_pct']:.1f}%.",
        f"- Affordability measure = 12 x mean 2024 Zillow asking rent / ACS median renter household income. "
        f"Pool median: {summary['median_rent_to_income_pct']:.1f}%. Only {int(summary['counties_at_or_below_30pct'])} "
        f"of {int(summary['counties'])} counties are at or below the 30% affordability benchmark.",
        f"- New movers pay more than sitting tenants: median Zillow asking rent is {premium:.0f}% above the ACS "
        "median gross rent of the same county.",
        f"- {int(summary['counties_flagged_low_reliability'])} pool counties have an ACS rent or renter-income "
        "estimate with CV > 0.15; they stay in the pool but are excluded from the shortlist.",
        "",
        "## Q1 - Low-rent counties and change during 2024",
        f"- Lowest mean asking rent: {cheapest['county_name']}, {cheapest['state_abbr']} "
        f"(${cheapest['zori_mean_2024']:,.0f}/month). Full list of 25: outputs/tables/q1_lowest_rent_counties.csv.",
        f"- Rents rose in {int(q1['counties_rent_rose'])} of {int(q1['counties'])} counties between January and December "
        f"2024 and fell in {int(q1['counties_rent_fell'])}. Median change {q1['change_median']:+.2f}% "
        f"(interquartile range {q1['change_p25']:+.2f}% to {q1['change_p75']:+.2f}%; "
        f"min {q1['change_min']:+.2f}%, max {q1['change_max']:+.2f}%).",
        "",
        "## Q2 - Is lower rent the same as more affordable?",
        f"- Only {int(q2['overlap_100_cheapest_and_100_most_affordable'])} of the 100 lowest-rent counties are also among "
        "the 100 most affordable once renter income is considered.",
        f"- {int(q2['cheap100_above_30pct'])} of the 100 lowest-rent counties still exceed the 30% benchmark, and "
        f"{int(q2['cheap100_less_affordable_than_median'])} of them are less affordable than the pool median.",
        f"- Rent level and the rent-to-income ratio are only moderately related (Spearman rho = "
        f"{spearman['rent_vs_ratio']:.2f}), because higher-rent counties also tend to have higher renter incomes "
        f"(Pearson r rent vs income = {q2['pearson_rent_vs_renter_income']:.2f}).",
        f"- Check against ACS: our ratio and the ACS median gross-rent-to-income (B25071) move together "
        f"(Spearman rho = {spearman['ratio_vs_acs_burden']:.2f}).",
        "",
        "## Q3 - Affordability vs unemployment",
        f"- The relationship is weak: Spearman rho = {spearman['ratio_vs_unemployment']:.2f} between the rent-to-income "
        f"ratio and the unemployment rate (Pearson r = {q3['pearson_ratio_vs_unemployment']:.2f}). Affordable housing "
        "does not systematically come with worse job markets, so the two must be checked county by county.",
        f"- {int(quad_a['counties'])} counties are both more affordable and lower-unemployment than the pool medians "
        f"(quadrant A: median ratio {quad_a['median_rent_to_income_pct']:.1f}%, median unemployment "
        f"{quad_a['median_unemployment_pct']:.1f}%), versus {int(quad_d['counties'])} in quadrant D "
        f"({quad_d['median_rent_to_income_pct']:.1f}%, {quad_d['median_unemployment_pct']:.1f}%).",
        "- Top 5 of the 25-county shortlist (balance score): "
        + "; ".join(f"{r.county_name}, {r.state_abbr} (ratio {r.rent_to_renter_income_pct:.1f}%, "
                    f"unemployment {r.unemployment_rate_pct:.1f}%)" for r in top.itertuples()) + ".",
        "",
        "## Limitations",
        "- County medians describe all residents, not specifically young adults or new graduates.",
        "- Zillow covers counties with enough listings; ACS 1-year covers areas with 65,000+ people, so the pool "
        "leans toward larger counties. Connecticut drops out because sources use different geographies.",
        "- ZORI is an asking-rent index for typical units, not actual rent paid; a 2024 annual mean smooths seasonality.",
        "- ACS estimates carry sampling error (CV flags); the balance score weights rent burden and unemployment equally.",
        "",
        "Figures: " + ", ".join(f"outputs/figures/{f}" for f in figures),
    ]
    (config.OUTPUT_DIR / "key_findings.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("  outputs/key_findings.md")


if __name__ == "__main__":
    main()
