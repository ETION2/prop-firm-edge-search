# prop-firm-edge-search

A systematic search for tradable edges in FX, crypto and index CFDs under prop-firm constraints: method, code, results and a closed negative result.

![The tracker, main page](images/Main%20Page%20SS.png)

## Summary

I'm an engineering student at the University of Queensland. In 2025 I started trading as a retail trader, and I soon realised I had no way to tell whether anything I was doing had an edge. This repo is what I did instead: a structured search, written down as it ran, for anything tradable within the limits of a prop-firm account.

The result is negative, and I'm treating it as a result. Some effects are real, but every one I could test was either smaller than the cost of trading it, or indistinguishable from noise at pass bars fixed before the run. No strategy came out of it. What did come out is a method, a record of what was tested and closed, and a clear view of what was never measured.

## What I tested

I organised the search around four families, which are the places an edge can come from:

![Edge families, with where each stands](images/Edge%20Famalies%20SS.png)

- **Behavioural** (traders' habits and reactions): measured on FX and crypto. Short-horizon reversal is real but too small to survive costs, and I found no trend following. Closed.
- **Structural flows** (rule-driven trades that happen whatever the price, such as fixings, month-end and index-linked rebalancing): measured where the data allowed, and closed on data where it didn't. Every one that could be tested was below cost or showed nothing. Closed.
- **Capacity limits** (markets too small for large funds): not offered on prop-firm accounts, so not testable.
- **Risk premium** (being paid for bearing risk others avoid): a poor fit for prop-firm loss limits, so untested.

Other markets (commodities, single stocks, further FX pairs) were assumed to behave like the ones I tested. They were not measured, and the tracker marks them that way.

## How it was done

![The six-stage pipeline](images/The%20Pipeline%20SS%20.png)

The work follows a six-stage pipeline: idea generation, signal testing, module assembly, optimization, validation and deployment. I learned it in reverse. I started at deployment, with no process, and worked backwards, which is part of why the record is honest about how little got through the later stages.

The method that made the results believable:

- Pass bars were fixed before every run and never loosened afterwards.
- A validation period was sealed from the start of the structured work and never opened.
- Every effect had to clear trading costs, not just be statistically significant.
- The number of cells tested was counted, and the bar adjusted for it, because the best of many looks good by luck.
- Every result was recomputed independently from the raw output before it was logged.
- Every script was reviewed by a human, and all work stayed within prop-firm rules (no martingale, no grid).

## What this does not show

This is not evidence that trading can't work. It shows that these avenues, on this data, under these constraints, did not clear these bars. Specifically:

- Anything marked "assumed" in the tracker was reasoned from similar markets, not measured.
- Very small effects could exist below what these tests could detect.
- Some instruments had only a few years of usable minute data.
- My earliest work (in PineScript, before the structured search) used data up to 2025, so the first strategies were not designed blind to it. Every one of them failed, so no result depends on it.

## Disclosure

This document, and the code behind it, were built with AI assistance. The test design, pass bars and every decision were mine, each script was reviewed by a human, and every result was recomputed independently from the raw output before being logged.

## What's in this repo

- `strategy-development-audit` is the full record as an HTML file. DOWNLOAD IT TO VIEW and open it in a browser. It covers every test in order, the coverage grid, the four families, and the lessons.
- `scripts/` holds the MQL5 code for the tests and event studies.
- `results/` holds result files from the runs.
- `specs/` holds the spec and handoff documents written before each script.
- `images/` holds the screenshots on this page.

Not every file from the project survived or is complete, and the folders are not in a perfect order. The tracker is the authoritative record.

## What I'd take from it

- A statistically real effect can still be smaller than the cost of trading it.
- Decide the pass bar before the run, not after.
- Check the data before the test. A provider doesn't always hold the history it appears to.
- A published result is a lead, not evidence, until it holds on your own data.

## Status

Chapter 1 is closed for now. Trading is parked, not abandoned, and I'll reopen it only with a new idea that has a reason behind it.

Contact: (https://www.linkedin.com/in/ethan-tiong-22b808320/)

*P.S. In the tracker's pipeline section, each stage block can be clicked to expand it for more detail.*
