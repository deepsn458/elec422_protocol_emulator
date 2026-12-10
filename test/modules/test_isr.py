"""cocotb checks for the ISR module testbench."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer


# The checks follow tb_isr's DATA_WIDTH parameter (len(dut.din)), so they
# work at any width.


def width(dut):
    return len(dut.din)


def bits_of(n, w):
    """The count field encodes DATA_WIDTH as 0."""
    return w if n == 0 else n


def model_shift(q, src, n, right, w):
    m = bits_of(n, w)
    src &= (1 << m) - 1
    if right:
        return ((q >> m) | (src << (w - m))) & ((1 << w) - 1)
    return ((q << m) | src) & ((1 << w) - 1)


def model_cnt(cnt, n, w):
    return min(cnt + bits_of(n, w), w)


async def setup(dut):
    dut.rst.value = 1
    dut.ce.value = 1
    idle(dut)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst.value = 0


def idle(dut):
    dut.load.value = 0
    dut.shift.value = 0
    dut.load_cnt.value = 0
    dut.n.value = 0
    dut.dir.value = 0
    dut.din.value = 0


async def tick(dut):
    """Let one rising edge happen, then sample just after it."""
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")


async def load(dut, value, count):
    await FallingEdge(dut.clk)
    idle(dut)
    dut.load.value = 1
    dut.din.value = value
    dut.load_cnt.value = count
    await tick(dut)
    assert int(dut.q.value) == value
    assert int(dut.cnt.value) == min(count, width(dut))


async def shift(dut, src, n, right):
    await FallingEdge(dut.clk)
    idle(dut)
    dut.shift.value = 1
    dut.din.value = src
    dut.n.value = n
    dut.dir.value = int(right)
    w = width(dut)
    exp_q = model_shift(int(dut.q.value), src, n, right, w)
    exp_cnt = model_cnt(int(dut.cnt.value), n, w)
    await Timer(1, unit="ns")
    assert int(dut.shift_q.value) == exp_q, f"shift_q {int(dut.shift_q.value):08x} != {exp_q:08x}"
    assert int(dut.shift_cnt.value) == exp_cnt
    await tick(dut)
    assert int(dut.q.value) == exp_q, f"q {int(dut.q.value):08x} != {exp_q:08x}"
    assert int(dut.cnt.value) == exp_cnt


@cocotb.test()
async def test_isr_directed(dut):
    await setup(dut)
    w = width(dut)
    mask = (1 << w) - 1
    assert int(dut.q.value) == 0
    assert int(dut.cnt.value) == 0

    # Spec examples: left shift fills the bottom, right shift fills the top.
    await load(dut, 0x5, 0)
    await shift(dut, 0xB, 4, right=False)
    assert int(dut.q.value) == 0x5B
    await load(dut, 0xA5 << (w - 8), 0)
    await shift(dut, 0xB, 4, right=True)
    assert int(dut.q.value) == 0xBA << (w - 8)

    # n = 0 means DATA_WIDTH bits; source bits above n are ignored.
    await shift(dut, 0x01234567 & mask, 0, right=True)
    assert int(dut.q.value) == 0x01234567 & mask
    assert int(dut.cnt.value) == w
    await load(dut, 0, 0)
    await shift(dut, 0xFFFFFFF5 & mask, 3, right=False)
    assert int(dut.q.value) == 0x5

    # UART-style receive: eight 1-bit right shifts put the byte in the top 8 bits.
    await load(dut, 0, 0)
    for i in range(8):
        await shift(dut, (0x5A >> i) & 1, 1, right=True)
    assert int(dut.q.value) == 0x5A << (w - 8)
    assert int(dut.cnt.value) == 8

    # Count saturation and load_cnt clamping (largest load_cnt the port holds).
    await load(dut, 0, w - 2)
    await shift(dut, 1, 5, right=False)
    assert int(dut.cnt.value) == w
    await load(dut, 0, 2 * w - 1)


@cocotb.test()
async def test_isr_control(dut):
    await setup(dut)

    # Load wins over shift in the same cycle (autopush clears the ISR).
    await load(dut, 0xFF, 8)
    await FallingEdge(dut.clk)
    idle(dut)
    dut.load.value = 1
    dut.shift.value = 1
    dut.n.value = 4
    await tick(dut)
    assert int(dut.q.value) == 0
    assert int(dut.cnt.value) == 0

    # With ce low, nothing changes.
    w = width(dut)
    pattern = 0x11111111 & ((1 << w) - 1)
    await load(dut, pattern, 4)
    await FallingEdge(dut.clk)
    dut.ce.value = 0
    idle(dut)
    dut.shift.value = 1
    dut.din.value = 0xF
    dut.n.value = 4
    await tick(dut)
    await FallingEdge(dut.clk)
    idle(dut)
    dut.load.value = 1
    await tick(dut)
    assert int(dut.q.value) == pattern
    assert int(dut.cnt.value) == 4

    # With ce high but no strobe, the register holds.
    await FallingEdge(dut.clk)
    dut.ce.value = 1
    idle(dut)
    await tick(dut)
    assert int(dut.q.value) == pattern
    assert int(dut.cnt.value) == 4

    # Reset in the middle of a run.
    await FallingEdge(dut.clk)
    dut.rst.value = 1
    await tick(dut)
    assert int(dut.q.value) == 0
    assert int(dut.cnt.value) == 0


@cocotb.test()
async def test_isr_random(dut):
    await setup(dut)
    w = width(dut)
    rng = random.Random(422)
    for _ in range(2000):
        if rng.randrange(8) == 0:
            await load(dut, rng.getrandbits(w), rng.randrange(2 * w))
        else:
            await shift(dut, rng.getrandbits(w), rng.randrange(w), rng.randrange(2) == 1)
