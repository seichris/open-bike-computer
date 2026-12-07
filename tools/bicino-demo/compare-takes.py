"""Measure visible changes and panel traffic from the two timed SD captures."""
from pathlib import Path
import importlib.util
import json
import re
import statistics
import sys

tool=Path(__file__).with_name("encode-panel.py")
spec=importlib.util.spec_from_file_location("encoder",tool)
encoder=importlib.util.module_from_spec(spec)
spec.loader.exec_module(encoder)

def evidence(take):
    wire = take/"panel.bcv"
    progress=take/"progress.txt"
    start,end=encoder.ride_times(progress)
    offset=min(json.loads((take/"clock.json").read_text()))
    timeline=list(encoder.packets(wire))
    start=max(timeline[0][2],start-offset-400)
    end=min(timeline[-1][2],end-offset-90)
    clip=json.loads((take/"video-stats.json").read_text())
    log=(take/"device.log").read_text(errors="replace")
    panel=re.search(r"PANELWIN mode=(\w+) full=(\d+) partial=(\d+) unchanged=(\d+) panelBytes=(\d+) fullTransferUs=(\d+) partialTransferUs=(\d+)",log)
    mode,full,small,same,bytes_written,full_us,small_us=panel.groups()
    full,small,same,bytes_written,full_us,small_us=map(int,(full,small,same,bytes_written,full_us,small_us))
    frames={}; previous=None; changed=[]
    for _,seq,shown,base,payload in timeline:
        current=encoder.decode(payload,frames.get(base))
        frames[seq]=current
        if start <= shown < end and current != previous:
            changed.append(shown)
        previous=current
    began, finished=encoder.ride_times(progress)
    began,finished=began-offset,finished-offset
    draws=[]
    for render in re.finditer(r"COLDWORK end frame=\d+ stage=0 t=(\d+) blockMs=(\d+) drawMs=(\d+) ok=1",log):
        rendered_at,block_ms,draw_ms=map(int,render.groups())
        if began <= rendered_at <= finished:
            draws.append(draw_ms)
    return dict(
        clip=clip,mode=mode,visible_changes=len(changed),
        visible_changes_per_s=len(changed)/clip["duration_s"],
        largest_gap_between_visible_changes_ms=max(b-a for a,b in zip(changed,changed[1:])) if len(changed)>1 else None,
        panel_full_writes=full,panel_partial_writes=small,panel_skipped_identical=same,
        whole_take_panel_bytes=bytes_written,
        qspi_avg_bytes_per_partial=(bytes_written-full*466*466*2)/small if small else None,
        qspi_mean_full_ms=full_us/full/1000 if full else None,
        qspi_mean_partial_ms=small_us/small/1000 if small else None,
        full_draw_count=len(draws),full_draw_median_ms=statistics.median(draws) if draws else None,
    )

print(json.dumps({key:evidence(Path(file)) for key,file in zip(("arrow","full"),sys.argv[1:])},indent=2))
