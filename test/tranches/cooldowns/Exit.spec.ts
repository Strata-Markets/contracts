import { HardhatProvider } from 'dequanto/hardhat/HardhatProvider';
import { UTest } from 'atma-utest'
import { $usde } from '../utils/$usde';
import { $erc20 } from '../utils/$erc20';
import { $tranche } from '../utils/$tranche';
import { $hh } from '../utils/$hh';
import { $require } from 'dequanto/utils/$require';
import { $bigint } from 'dequanto/utils/$bigint';
import { $erc4626 } from '../utils/$erc4626';
import { $exitMode } from '@s/utils/$exitMode';
import { $date } from 'dequanto/utils/$date';
import { $ethena } from '../utils/$ethena';
import { $promise } from 'dequanto/utils/$promise';
import { $address } from 'dequanto/utils/$address';


let hh = new HardhatProvider();
let alice = await hh.deployer(1);

let {
    jrtVault,
    srtVault,
    strategy,
    erc20Cooldown,
    unstakeCooldown,
    sharesCooldown,
    accounting,
    cdo,
    USDe,
    sUSDe,
} = await $hh.test.deploy();

let {
    configManager
} = await $hh.test.factory.ensureConfigManager();


let {
    client,
    deployer
} = $hh.test;

await $erc20.mint(USDe, deployer, alice, 1e6);

//await strategy.$receipt().setCooldowns($hh.test.factory.accounts.timelock.admin, 0n, 0n);
await $ethena.setCooldownDuration(sUSDe, deployer, 0);
await accounting.$receipt().setMinimumJrtSrtRatio(deployer, $bigint.toWei(0.01))
await accounting.$receipt().setMinimumJrtSrtRatioBuffer(deployer, $bigint.toWei(0.01))


await $hh.test.factory.addRoles({
    [cdo.address]: [
        await sharesCooldown.COOLDOWN_WORKER_ROLE()
    ]
});

await $hh.test.snapshot('exit');

UTest.create({
    async $after () {
        await $hh.test.reset();
    },
     async $teardown () {
        await $hh.test.reset('exit');
    },
    async 'coverage checks' () {

        // Alice deposits into jrt and srt vaults
        await $usde.mint(USDe, alice, 1000.0);
        await $tranche.deposit(jrtVault, alice, USDe, 300.0);

        // Senior === 0, the coverage must be uint32.max
        let coverage = await cdo.coverage();
        $require.eq(coverage, 2 ** 32 - 1);

        // Senior === Junior, the coverage must be 100%
        await $tranche.deposit(srtVault, alice, USDe, 300.0);
        coverage = await cdo.coverage();
        $require.eq(coverage, 1e6);
    },
    async 'junior redemption' () {

        await $tranche.deposit(jrtVault, alice, USDe, 100.0);
        await $tranche.deposit(srtVault, alice, USDe, 100.0);

        await $exitMode.set(sharesCooldown, configManager, jrtVault.address, [
            { covPct: 5, feePct: 10, lock: $date.parseTimespan('1day', { get: 's' })  },
            { covPct: 10, feePct: 5, lock: $date.parseTimespan('8hours', { get: 's' })  },
            { covPct: 0, feePct: 1, lock: 0  },
        ]);

        await $hh.test.snapshot('exit-jrt');
        return UTest.create({
            async $teardown () {
                await $hh.test.reset('exit-jrt');
            },
            async 'should exit with 1% fee' () {
                await $util.ensureCoverage(20, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await jrtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(jrtVault, alice, shares);
                let fee = $bigint.toEther(assets) * .01;
                $require.eq(fee, 10 * 0.01, `Should accrue 1% fee`);
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'should exit with 5% fee and 8hours shares-lock' () {
                await $util.ensureCoverage(8, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await jrtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(jrtVault, alice, shares);
                $require.eq(assetsFact, 0n);
                let fee = $bigint.toEther(assets) * .05;

                await client.debug.mine('1hour');
                let { error } = await $promise.caught(sharesCooldown.$receipt().finalize(alice, jrtVault.address, alice.address));
                $require.match(/NothingToFinalize/, error?.message);

                await client.debug.mine('8hours');
                let assetsBefore = await USDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalize(alice, jrtVault.address, alice.address);
                assetsFact = await USDe.balanceOf(alice.address) - assetsBefore;

                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'should exit with 10% fee and 1day shares-lock' () {
                await $util.ensureCoverage(4, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await jrtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(jrtVault, alice, shares);
                $require.eq(assetsFact, 0n);
                let fee = $bigint.toEther(assets) * .10;

                await client.debug.mine('1hour');
                let { error } = await $promise.caught(sharesCooldown.$receipt().finalize(alice, jrtVault.address, alice.address));
                $require.match(/NothingToFinalize/, error?.message);

                await client.debug.mine('1day');
                let assetsBefore = await USDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalize(alice, jrtVault.address, alice.address);
                assetsFact = await USDe.balanceOf(alice.address) - assetsBefore;

                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            }
        })
    },
    async 'redemption amount aware coverage' () {
        await $tranche.deposit(jrtVault, alice, USDe, 250);
        await $tranche.deposit(srtVault, alice, USDe, 1_000);
        for (const vault of [jrtVault, srtVault]) {
            await $exitMode.set(sharesCooldown, configManager, vault.address, [
                { covPct: 5, feePct: 0, lock: '7days' },
                { covPct: 20, feePct: 0, lock: '14days' },
                { covPct: 0, feePct: 0, lock: 0 },
            ]);
        }
        await cdo.$receipt().setExitFees({ address: configManager.address, type: 'impersonated' }, 0n, 0n);
        await $hh.test.snapshot('exit-amount-aware');

        async function checkExit(method: 'redeem' | 'withdraw', amount: number, days: number, senior = false) {
            const vault = senior ? srtVault : jrtVault;
            if (senior) {
                // Previously locked Junior shares leave 10% unlocked coverage.
                await jrtVault.$receipt().transfer(alice, sharesCooldown.address, $bigint.toWei(150));
            }
            $require.eq(await cdo.coverage(), senior ? 100_000 : 250_000);
            const baseAssets = $bigint.toWei(amount);
            const duration = days * 24 * 60 * 60;
            const expectedMode = days === 0 ? 1 : 3; // Fee / SharesLock
            const mode = await cdo.calculateExitMode(vault.address, alice.address, baseAssets);
            $require.eq(mode.mode, expectedMode);
            $require.eq(mode.cooldownSeconds, duration);
            $require.eq(mode.fee, 0n);

            const assetsBefore = await USDe.balanceOf(alice.address);
            const sharesBefore = await vault.balanceOf(alice.address);
            // The fixture starts at a 1:1 share price, so both calls represent the same exit.
            const tx = method === 'redeem'
                ? await vault.$receipt().redeem(alice, baseAssets, alice.address, alice.address)
                : await vault.$receipt().withdraw(alice, baseAssets, alice.address, alice.address);
            const exits = vault.extractLogsOnExit(tx.receipt);
            $require.eq(exits.length, 1);
            $require.eq(exits[0].params.exitMode, expectedMode);
            $require.eq(exits[0].params.cooldownSeconds, duration);
            $require.eq(exits[0].params.exitFee, 0n);
            $require.eq(await vault.balanceOf(alice.address), sharesBefore - baseAssets);

            const assetsReceived = await USDe.balanceOf(alice.address) - assetsBefore;
            const balance = await sharesCooldown.balanceOf(vault.address, alice.address);
            if (days === 0) {
                $require.eq(assetsReceived, baseAssets);
                $require.eq(balance.totalRequests, 0);
                $require.eq(await vault.balanceOf(sharesCooldown.address), 0n);
            } else {
                $require.eq(assetsReceived, 0n);
                $require.eq(balance.totalRequests, 1);
                $require.eq(balance.pending, baseAssets);
                const request = await sharesCooldown.activeRequests(vault.address, alice.address, 0n);
                const block = await client.getBlock(tx.receipt.blockNumber);
                $require.eq(request.unlockAt, Number(block.timestamp) + duration);
                $require.eq(request.shares, baseAssets);
                $require.eq(await vault.balanceOf(sharesCooldown.address), baseAssets);
            }
            // Locked Senior shares remain outstanding claims; only an actual redemption reduces Senior NAV.
            const seniorAssetsRedeemed = days === 0 ? BigInt(amount) : 0n;
            const expectedCoverage = senior
                ? 100n * 1_000_000n / (1_000n - seniorAssetsRedeemed)
                : (250n - BigInt(amount)) * 1_000_000n / 1_000n;
            $require.eq(await cdo.coverage(), Number(expectedCoverage));
        }

        const suite = {
            async $teardown () {
                await $hh.test.reset('exit-amount-aware');
            },
            async 'small senior redemption remains locked' () {
                await checkExit('redeem', 100, 14, true);
            },
            async 'large senior redemption raises coverage and removes lock' () {
                await checkExit('redeem', 600, 0, true);
            },
        };
        for (const method of ['redeem', 'withdraw'] as const) {
            for (const [amount, days, coverage] of [
                [10, 0, '24%'],
                [49, 0, '20.1%'],
                [50, 14, '20% (upper boundary)'],
                [150, 14, '10%'],
                [199, 14, '5.1%'],
                [200, 7, '5% (lower boundary)'],
                [210, 7, '4%'],
            ] as const) {
                suite[`${method} ${amount}: ${coverage} coverage, ${days} days lock`] = async () => {
                    await checkExit(method, amount, days);
                };
            }
        }
        return UTest.create(suite);
    },
    async 'senior redemption' () {

        await $tranche.deposit(jrtVault, alice, USDe, 100.0);
        await $tranche.deposit(srtVault, alice, USDe, 100.0);

        await $exitMode.set(sharesCooldown, configManager, srtVault.address, [
            { covPct: 5, feePct: 10, lock: $date.parseTimespan('1day', { get: 's' })  },
            { covPct: 10, feePct: 5, lock: $date.parseTimespan('8hours', { get: 's' })  },
            { covPct: 0, feePct: 1, lock: 0  },
        ]);

        await $hh.test.snapshot('exit-srt');
        return UTest.create({
            async $teardown () {
                await $hh.test.reset('exit-srt');
            },
            async 'should exit with 1% fee' () {
                await $util.ensureCoverage(20, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await srtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(srtVault, alice, shares);
                let fee = $bigint.toEther(assets) * .01;
                $require.eq(fee, 10 * 0.01, `Should accrue 1% fee`);
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'should exit with 5% fee and 8hours shares-lock' () {
                await $util.ensureCoverage(8, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await srtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(srtVault, alice, shares);
                $require.eq(assetsFact, 0n);
                let fee = $bigint.toEther(assets) * .05;

                await client.debug.mine('1hour');
                let { error } = await $promise.caught(sharesCooldown.$receipt().finalize(alice, srtVault.address, alice.address));
                $require.match(/NothingToFinalize/, error?.message);

                await client.debug.mine('8hours');
                let assetsBefore = await USDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalize(alice, srtVault.address, alice.address);
                assetsFact = await USDe.balanceOf(alice.address) - assetsBefore;

                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'should exit with 10% fee and 1day shares-lock' () {
                await $util.ensureCoverage(4, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await srtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(srtVault, alice, shares);
                $require.eq(assetsFact, 0n);
                let fee = $bigint.toEther(assets) * .10;

                await client.debug.mine('1hour');
                let { error } = await $promise.caught(sharesCooldown.$receipt().finalize(alice, srtVault.address, alice.address));
                $require.match(/NothingToFinalize/, error?.message);

                await client.debug.mine('1day');
                let assetsBefore = await USDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalize(alice, srtVault.address, alice.address);
                assetsFact = await USDe.balanceOf(alice.address) - assetsBefore;

                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            }
        })
    },
    async 'should use old exit fee flow' () {
        await $tranche.deposit(jrtVault, alice, USDe, 100.0);
        await $tranche.deposit(srtVault, alice, USDe, 100.0);

        await $hh.test.snapshot('exit-old-fee');
        return UTest.create({
            async $teardown () {
                await $hh.test.reset('exit-old-fee');
            },
            async 'when no lockup bounds' () {
                await $exitMode.set(sharesCooldown, configManager, srtVault.address, [
                    { covPct: 0, feePct: 0, lock: 0  },
                    { covPct: 0, feePct: 0, lock: 0  },
                    { covPct: 0, feePct: 0, lock: 0  },
                ]);
                await cdo.$receipt().setExitFees({
                    address: configManager.address,
                    type: 'impersonated'
                }, BigInt(0.003e18), BigInt(0.003e18));

                await $util.ensureCoverage(20, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await srtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(srtVault, alice, shares);
                let fee = $bigint.toEther(assets) * .003;
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'when empty default bound' () {
                await $exitMode.set(sharesCooldown, configManager, srtVault.address, [
                    { covPct: 10, feePct: 2, lock: 60  },
                    { covPct: 30, feePct: 0, lock: 120  },
                    { covPct: 0, feePct: 0, lock: 0  },
                ]);
                await cdo.$receipt().setExitFees({
                    address: configManager.address,
                    type: 'impersonated'
                }, BigInt(0.0025e18), BigInt(0.0025e18));

                await $util.ensureCoverage(60, { jrt: 1000.0 });
                let shares = BigInt(10e18);
                let assets = await srtVault.convertToAssets(shares);
                let assetsFact = await $erc4626.redeem(srtVault, alice, shares);
                let fee = $bigint.toEther(assets) * .0025;
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            }
        })
    },
    async 'should early exit the shares cooldown' () {
        const DAYS = 8;
        await $tranche.deposit(jrtVault, alice, USDe, 100.0);
        await $tranche.deposit(srtVault, alice, USDe, 100.0);

        await $exitMode.set(sharesCooldown, configManager, jrtVault.address, [
            { covPct: 70, feePct: 0, lock: $date.parseTimespan(`${DAYS}days`, { get: 's' })  },
        ]);
        await sharesCooldown.$receipt().setVaultEarlyExitFee(deployer, jrtVault.address, BigInt(0.01e18));

        let amount = BigInt(10e18);
        let assets = await jrtVault.convertToAssets(amount);
        let assetsFact = await $erc4626.redeem(jrtVault, alice, 10.0);
        $require.eq(assetsFact, 0n);

        return UTest.create({
            async $before () {
                await $hh.test.snapshot('early-exit');
            },
            async $teardown () {
                await $hh.test.reset('early-exit');
            },
            async 'default_token' () {
                let balanceBefore = await USDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalizeWithFee(alice, jrtVault.address, $address.ZERO, alice.address, 0n, {
                    shares: 0n,
                    daysLeft: 0n,
                });
                assetsFact = await USDe.balanceOf(alice.address) - balanceBefore;
                let fee = $bigint.toEther(assets) * 0.01 * DAYS;
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'overridden_token' () {
                let balanceBefore = await sUSDe.balanceOf(alice.address);
                await sharesCooldown.$receipt().finalizeWithFee(alice, jrtVault.address, sUSDe.address, alice.address, 0n, {
                    shares: 0n,
                    daysLeft: 0n,
                });
                assetsFact = await sUSDe.balanceOf(alice.address) - balanceBefore;
                let fee = $bigint.toEther(assets) * 0.01 * DAYS;
                $require.eq($bigint.toEther(assetsFact) + fee, $bigint.toEther(assets));
            },
            async 'fail on guard' () {
                let { error: errorShares } = await $promise.caught(sharesCooldown.$receipt().finalizeWithFee(alice, jrtVault.address, sUSDe.address, alice.address, 0n, {
                    shares: 500n,
                    daysLeft: 0n,
                }));
                $require.match(/UnexpectedShares/, errorShares.message);

                let { error: errorDays } = await $promise.caught(sharesCooldown.$receipt().finalizeWithFee(alice, jrtVault.address, sUSDe.address, alice.address, 0n, {
                    shares: $bigint.toWei(10),
                    daysLeft: 5n,
                }));
                $require.match(/UnexpectedDays/, errorDays.message);
            },
            async 'should fail after minimumJrtSrtRatio is reached' () {
                await accounting.$receipt().setMinimumJrtSrtRatioBuffer(deployer, $bigint.toWei(0.95))
                await accounting.$receipt().setMinimumJrtSrtRatio(deployer, $bigint.toWei(0.95))
                let { error } = await $promise.caught(sharesCooldown.$receipt().finalizeWithFee(alice, jrtVault.address, $address.ZERO, alice.address, 0n, {
                    shares: 0n,
                    daysLeft: 0n,
                }));
                $require.match(/MaxRedemptionLimitReached/, error.message)
            }
        });

    },

    async 'should revert on exit when coverage is below minimumJrtSrtRatio' () {
        await $tranche.deposit(jrtVault, alice, USDe, 100.0);
        await $tranche.deposit(srtVault, alice, USDe, 100.0);

        await $exitMode.set(sharesCooldown, configManager, jrtVault.address, [
            { covPct: 1,  feePct: 2  , lock: $date.parseTimespan('8days', { get: 's' })  },
            { covPct: 70, feePct: 1.5, lock: $date.parseTimespan('8days', { get: 's' })  },
        ]);

        let assetsFact = await $erc4626.redeem(jrtVault, alice, 10.0);
        $require.eq(assetsFact, 0n);

        await accounting.$receipt().setMinimumJrtSrtRatioBuffer(deployer, BigInt(1.10e18));
        await accounting.$receipt().setMinimumJrtSrtRatio(deployer, BigInt(1.10e18));
        await client.debug.mine('10days');

        // new redemption should fail
        let { error } = await $promise.caught($erc4626.redeem(jrtVault, alice, 10.0));
        $require.match(/ERC4626ExceededMaxRedeem/, error.message);

        // finalization works
        let before = await USDe.balanceOf(alice.address);
        await sharesCooldown.$receipt().finalize(alice, jrtVault.address, alice.address);
        let received = $bigint.toEther(await USDe.balanceOf(alice.address) - before);

        $require.eq(received, 10 - 10 * 0.015);
    }
})


namespace $util {
    export async function ensureCoverage (cov: number, minimums?: { jrt?: number, srt?: number }) {
        let { jrtNav, srtNav } = await cdo.totalAssetsUnlocked();
        let jrtNavEth = $bigint.toEther(jrtNav);
        let srtNavEth = $bigint.toEther(srtNav);

        let current = jrtNavEth / srtNavEth * 100;
        if (current < cov) {
            let amount = cov / 100 * srtNavEth - jrtNavEth;
            await $erc4626.deposit(jrtVault, alice, $bigint.toWei(amount));
            jrtNavEth += amount;
        } else if (current > cov) {
            let amount = jrtNavEth  * 100 / cov - srtNavEth;
            await $erc4626.deposit(srtVault, alice, $bigint.toWei(amount));
            srtNavEth += amount;
        }

        let scale = 1;
        if (minimums?.jrt > jrtNavEth) {
            scale = minimums.jrt / jrtNavEth;
        }
        if (minimums?.srt > srtNavEth) {
            scale = Math.max(scale, minimums.srt / srtNavEth);
        }
        if (scale > 1) {
            await $erc4626.deposit(jrtVault, alice, $bigint.toWei(jrtNavEth * scale - jrtNavEth));
            await $erc4626.deposit(srtVault, alice, $bigint.toWei(srtNavEth * scale - srtNavEth));
        }
    }
}
