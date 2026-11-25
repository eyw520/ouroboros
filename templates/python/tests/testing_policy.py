"""Hold the gate's tests to the testing policy, loaded by `-p testing_policy` from the pytest config: a test module's
suffix names its layer and marks its tests, the gate leaves the slow layers out unless `-m` asks for them, every test
opens by naming its input, its output and the mistake it catches, and `--budget` caps what any one test may cost."""

from __future__ import annotations

from collections import defaultdict
from collections.abc import Iterator, Mapping, Sequence, Set
import inspect
from pathlib import Path
import re
from types import FunctionType, ModuleType

import pytest


# A test module's suffix names its layer; the plugin marks its tests with it and refuses any other layer marker.
LAYERS = {"_unit": "unit", "_integration": "integration", "_feature": "feature", "_sweep": "sweep", "_live": "live"}
# Layers the gate leaves out: whole-suite or long-input sweeps and billable or external services, run by `-m sweep`
# or `-m live`; done here rather than by `-m` in addopts, which would switch off testmon's test selection.
OUTSIDE_THE_GATE = {"sweep", "live"}
# Modules adopted before the opening rule, exempt until backfilled; the set only shrinks, and the plugin says when.
BACKFILL: set[str] = set()
# A test opens by saying what it feeds the code and what it expects back, then the mistake that would fail it.
OPENING = re.compile(r"Input:\s.*Output:\s.*\nCatches: \S", re.DOTALL)
# Seconds each test's setup and call took, for `--budget` and the serial total printed after every run.
SPENT: dict[str, float] = defaultdict(float)


def pytest_addoption(parser: pytest.Parser) -> None:
    parser.addoption(
        "--budget",
        type=float,
        default=None,
        help="fail the session when any test's setup and call together take longer than this many seconds",
    )


def layer_of(path: Path) -> str | None:
    return next((layer for suffix, layer in LAYERS.items() if path.stem.endswith(suffix)), None)


def tests_in(module: ModuleType) -> Iterator[tuple[str, FunctionType]]:
    """Each test function a module defines, at module level and inside its test classes."""
    for name, obj in vars(module).items():
        if getattr(obj, "__module__", None) != module.__name__:
            continue
        if name.startswith("test") and inspect.isfunction(obj):
            yield name, obj
        elif name.startswith("Test") and inspect.isclass(obj):
            for member, function in vars(obj).items():
                if member.startswith("test") and inspect.isfunction(function):
                    yield f"{name}::{member}", function


def opening_problems(modules: Mapping[str, Sequence[tuple[str, str]]], backfill: Set[str] = BACKFILL) -> list[str]:
    """Each test whose opening string lacks its `Input:`, `Output:` or `Catches:` line, by module, and each module
    left on `backfill` once every test in it opens properly."""
    wrong = []
    for module, tests in modules.items():
        clean = [nodeid for nodeid, doc in tests if OPENING.match(doc)]
        if module in backfill:
            if tests and len(clean) == len(tests):
                wrong.append(f"{module}: every test opens properly; drop it from BACKFILL")
            continue
        wrong += [
            f"{nodeid}: opens without its 'Input: ... Output: ...' string and a 'Catches:' line naming the mistake"
            for nodeid, doc in tests
            if nodeid not in clean
        ]
    return wrong


def layer_problems(items: Sequence[pytest.Item]) -> list[str]:
    """Each test whose module names no layer or whose own markers contradict it; every other test gets its layer."""
    wrong = []
    for item in items:
        layer = layer_of(item.path)
        if layer is None:
            wrong.append(f"{item.nodeid}: its module names no layer; end the file name with one of {sorted(LAYERS)}")
            continue
        others = ({mark.name for mark in item.iter_markers()} & set(LAYERS.values())) - {layer}
        if others:
            wrong.append(f"{item.nodeid}: in a {layer} module, marked {sorted(others)}")
        item.add_marker(layer)
    return wrong


@pytest.hookimpl(tryfirst=True)
def pytest_collection_modifyitems(session: pytest.Session, config: pytest.Config, items: list[pytest.Item]) -> None:
    # Whole modules, not the tests selected, so a run of one test never reads its module as fully backfilled.
    root = config.rootpath
    modules = {
        item.path: item.module for item in items if isinstance(item, pytest.Function) and item.module is not None
    }
    opened = {
        path.relative_to(root).as_posix(): [
            (f"{path.relative_to(root).as_posix()}::{name}", inspect.cleandoc(function.__doc__ or ""))
            for name, function in tests_in(module)
        ]
        for path, module in modules.items()
    }
    wrong = layer_problems(items) + opening_problems(opened)
    wrong += [f"{module}: no such module; drop it from BACKFILL" for module in BACKFILL if not (root / module).exists()]
    if wrong:
        raise pytest.UsageError("tests outside the testing policy:\n" + "\n".join(wrong))
    if config.getoption("markexpr"):
        return
    outside = [item for item in items if layer_of(item.path) in OUTSIDE_THE_GATE]
    if outside:
        config.hook.pytest_deselected(items=outside)
        items[:] = [item for item in items if layer_of(item.path) not in OUTSIDE_THE_GATE]


def pytest_runtest_logreport(report: pytest.TestReport) -> None:
    if report.when in ("setup", "call"):
        SPENT[report.nodeid] += report.duration


def pytest_terminal_summary(terminalreporter: pytest.TerminalReporter, config: pytest.Config) -> None:
    # The run's serial test time, so a change that grows the gate shows by how much.
    if SPENT and not hasattr(config, "workerinput"):
        terminalreporter.write_line(f"serial test time: {sum(SPENT.values()):.1f}s over {len(SPENT)} tests")


def pytest_sessionfinish(session: pytest.Session, exitstatus: int) -> None:
    budget = session.config.getoption("budget")
    if budget is None or hasattr(session.config, "workerinput"):
        return
    over = sorted(((seconds, nodeid) for nodeid, seconds in SPENT.items() if seconds > budget), reverse=True)
    if over:
        print(f"\n{len(over)} tests took longer than the {budget:g}s budget:")
        for seconds, nodeid in over:
            print(f"  {seconds:.1f}s {nodeid}")
        session.exitstatus = pytest.ExitCode.TESTS_FAILED
