# LendingMarket

Single-collateral money market. Suppliers deposit the base asset and earn interest, borrowers post
collateral and draw the base asset against it, and positions that fall below their borrowing power
can be liquidated.

**Find Submission Findings and Notes here: [Findings and Submission](#findings-and-submission)**

## Running it

The project is self-contained. `forge-std` is vendored under `lib/`, so no network access or
`forge install` is needed.

```bash
forge build
forge test
forge test -vvv --match-test <name>     # a single test, with traces
```

To run upgrade test, run
```bash
forge test --match-test test_upgradeFromOldImplementationPreservesExistingState
```

Requires Foundry. If you do not have it: `curl -L https://foundry.paradigm.xyz | bash && foundryup`

## Layout

```
src/
  LendingMarket.sol                 the implementation
  TransparentUpgradeableProxy.sol   the proxy the market is deployed behind
  interfaces/                       IERC20, IPriceOracle (Chainlink-style aggregator)
  mocks/                            test doubles for the base asset, collateral and oracle
script/
  Deploy.s.sol                      staging deployment, mirrors the production topology
test/
  LendingMarket.t.sol               the suite the market ships with today
```

## How it works

**Accounting.** Supplier and borrower balances are stored as *principal* and scaled by two global
indices, `baseSupplyIndex` and `baseBorrowIndex`. `accrueInterest()` advances both to the current
timestamp. Present value is `principal * index / 1e18`.

**Scaling.** Everything is 1e18 fixed point unless stated otherwise. The oracle quotes collateral
in base-asset terms, also 1e18.

**Borrowing power.** `collateralBalance * price * collateralFactor`, all 1e18 scaled. A position is
healthy while its borrowing power covers its debt. `isHealthy()` is the single source of truth for
this and is checked on any path that increases risk.

**Liquidation.** Once a position is unhealthy, anyone may repay part of its debt and receive
collateral in exchange, plus the liquidation incentive.

**Deployment.** Each market is an implementation behind its own `TransparentUpgradeableProxy`. All
market state lives in the proxy's storage. The admin address owns upgrades and risk parameters. A
separate pause guardian exists so the market can be stopped quickly without reaching for the admin
key.

## Roles

| Role | Held by | Remit |
|---|---|---|
| `admin` | governance timelock | upgrades, risk parameters, wiring |
| `pauseGuardian` | operations multisig | stopping the market in an incident |

## Listed markets

See `script/Deploy.s.sol` for the current staging configuration and the collateral assets listed
against the base asset.


## Findings and Submission

### Contents

- [Vulnerabilities](#vulnerabilities)
- [Reserve Factor and Protocol Reserves](#note-on-reservefactor-and-protocol-reserves)
- [Production Monitoring and Incident Runbook](#production-monitoring-and-incident-runbook)
- [Things to Insist Before Audit](#things-to-insist-before-audit)
- [Scope and Trade Offs](#scope-and-trade-offs)


### Vulnerabilities


1. **[CRITICAL] L264:** Collateral seizures while liquidation assumes baseToken and collateral token have the same value

**Description**: While determining the amount of collateral that needs to be seized corresponding to the borrower’s debt that is being repaid, the amount calculation currently is in the baseToken’s denominations but is not converted to collateral tokens denominations (units) when seizing them.

**Attack** - If the collateral token is worth higher than the baseToken, a liquidator can get higher collateral than the repaid debt is actually worth. The bigger the difference in value between these tokens the bigger the attack.

**Change** - Convert the seizeAmount in collateral token denominations using the oracle price (L265) before seizing the collateral


2. **[CRITICAL] L203:** Fee on transfer ERC20 as collateral breaks the collateral accounting

**Description**: Given it is assumed that two markets are live, and one of them is STRM (as per deploy script) which is denoted as a 2% fee on transfer token, The contract credits the collateral provider with amount, but the actual tokens received by the contract are less.

**Change** - Update the amounts on the basis of the tokens the contract actually receives. Also apply similar assumption to baseToken, given baseToken could also be a ‘fee on transfer’ token

3. **[HIGH] L325:** getPrice() oracle answer not validated

**Description**: The oracle answer is not validated for zero values, which could lead to the account being determined as not health (ishealthy() check) if the oracle returns zero values, and that could allow for liquidations (incorrectly even when the account might be actually healthy).

**Change** - Add a check to ensure the answer is not zero. Also add minimal oracle data validation include a max staleness check

4. **[HIGH]** Some Older ERC20 tokens (OMG, BNB) do not return a bool value on ERC20 methods. 

**Description:** (https://gist.githubusercontent.com/lukas-berlin/f587086f139df93d22987049f3d8ebd2/raw/1f937dc8eb1d6018da59881cbc633e01c0286fb0/Tokens%20missing%20return%20values%20in%20transfer) This would result in updating the lending market even when no tokens have moved.

**Attack**: If the baseTokens or collateral tokens are any of these tokens with missing return values, the lending market would be broken.

**Change** - Ideally use SafeERC20 from OpenZepp, but implemented local safeTransfer and safeTransferFrom helpers checking return values and data, to ensure these ERC20s are supported on the contract



5. **[MEDIUM]** Initialization values are not validated

**Description**: Addressese during initialization lack zero address checks and critical parameters like collateralFactor_ and liquidationIncentive_ are not validated during initilalization (like they are during setParameters)

**Change** - Add zero address checks, and limits for critical parameters



6. **[MEDIUM]** borrowRatePerSecond_ has missing upper bound configuration 

**Description**: borrowRatePerSecond_ has missing upper bound configuration which could be more ideal to avoid setting exorbitant amounts by the admin, that could break calculations (by making it overflow and revert potentially) or even just to avoid admin side errors

**Change** - Add a Max borrow rate per second constant and add validations against it.

7. **[MEDIUM]** Stronger checks for baseToken and collateral token decimals

**Description**: It is assumed in the contract that everything is scaled to 1e18, however there is no mention of token decimals. As per the calculations in the contract it seems like token decimals of 18 are also assumed and the calculations work correctly only then. 

**Change** - Add validation to ensure both baseToken and collateralToken decimals and also oracle decimals are 18 for compatible calculations, including setOracle()


8. **[LOW]** setOracle permissions need to be confirmed.

**Description**: The README documentation mentions the guardian having the power to pause contract, but giving it the power to setOracle might be too powerful as that can lead to incorrect liquidations if the contracts are pointed to malicious oracles.

**Change** - Change setOracle modifier from onlyGuardian to onlyAdmin


9. **[LOW]** Possibility of residue dust in repayment of debt while repay and liquidate.

**Description**: While repayment due to the conversion from repayment amount value and then value to principal (due to division) some dust might remain, to avoid that clear out the users principle when the intention is to repay entire debt (also while liquidation)

**Change** - add a condition to check the intention and accordingly clear out principle if it was full repayment.


10. **[INFO]** Other changes could be added to the getPrice() method to make sure the oracle price is working correctly

**Suggestion**: add round checks, staleness checks, decimal checks to make sure the contracts are always working with fresh oracle data


11. **[INFO]** Initialize the implementation contract. It is a best practice to also initialize the standalone implementation contract to avoid future user confusion


### Note on reserveFactor() and protocol reserves()
`reserves()` were added to represent accrued claims here. And the interest from borrowers are split between the reserve and the suppliers on the basis of the configurable reserveFactor. Calculation, rounding residue and dust is allocated to the suppliers, since the reserve amount is computed first and the residue of the interest is allocated to the suppliers.

Also since it is a reserve, if there is not enough actual base token liquidity, liquidity withdrawals and borrow methods are blocked in favor of the reserve and funds reserved for the reserve. However if enough base token liquidity still does not exist and its possible, the withdraw reserve can revert to, until liquidity is repaid


### Production Monitoring and Incident Runbook

- The primary thing that I would want to set up monitoring on is solvency. Market Solvency is the most important part of this contract, and I would set up detectors and constant monitoring on total supplied vs total borrowed. This would help set up checks such as “total borrowed must not be more than total supplied” for instance.
- Since this contract requires an oracle for functioning, my production monitoring dashboard would also keep track of the oracle health, including its uptime, price, last update, and contract reflections (or directly fetched from contracts)
- I would also keep track of Liquidations happening in the market, and sudden spikes in liqudiations or activity, even the volume and size would be important triggers to monitor.
- A general event tracking monitoring service, with special alerts on admin level actions, such as changeAdmin, setOracle, setParameters, proxy upgrades, and pause/unpause - to directly know and confirm updates on the contract
- Production monitoring should also track reserve value, claimable amount, could also keep track of the two indexes, to detect (any) large jumps.

#### Incident Runbook

If there is solvency detected for some reason, pause the specific market contract, verify transactions that led to this stage, monitor extensively (as this might indicate a hack or a contract bug)- Avoid pushing new updated implementation contracts to GitHub, test and upgrade the proxy with new implementation after extensive testing and review

If oracle data is stale or invalid, pause the affected markets, follow up with oracle source if necessary, investigate and only unpause after oracle is back up and valid

If incosistent liquidation occurs, pause contracts, find out affected addresses, transactions and arrange for communication

If things break after a proxy upgrade, pause the contract, detect issues, avoid upgrading the contract again at that point without complete analysis of the situation

An Update script was added under `test/UpgradeLendingMarket.t.sol`

### Things to insist before Audit

- Given the first version of contracts are live, as per the assumption - I think the first step would also be to check if totalCollateral > actual balance, because otherwise it would mean the 'ERC20 with fee on transfer' has some led to bad accoutning of the contract, and then some other remediation needs to be taken in addition to a proxy update. Becuase it would essentially mean fixing some of the past sorage 
- Use OpenZeppelin or other known libraries instead of implementing things like Pausable, Inititalizable, and even SafeERC20 because doing that makes it more maintainable and avoids errors
- I would fetch more details about the oracle and potentially add more fail-safes for the oracle, both of which will be useful information for the audit team.
- I would also add a note to the audit team about the update needing to be proxy compliant and to getting it double reviewed that the storage layout is still intact (after audit fixes too)
- Add more natspec doc that would be useful for both maintenance and the audit team


### Scope and Trade Offs

I prioritized making sure the contract was safe to deploy for its functionality. The first order of things was fixing these bugs. There were also some assumptions in the contracts, the most fundamental of which I tried to also to keep under regulations such that no discrepancies occur. 

There are also some informational things (or things nice to have, double check) that I included along with my findings. All in all, the objective was to make this contract sufficiently deployable and functional in a safe way.


Among things that were deliberately left out-

a) Further validations of the oracle data - Since the contracts utilize a general purpose Chainlink style price feed, I added minimal validations around the oracle data used by the contract, but more checks, validations and rules can be added to the contract to make sure the risks of the oracle are first understood and also protected from

b) The contract almost always scales everything by a factor of 1e18, however the tokens (base token and collateral token) are also assumed to have a decimal of 18 places as per the calculations used in the contract. I made sure this was strengthened and tightened by only allowing erc20’s of 18 decimals to be usable, but the calculations across the contract can also be updated to make the contract support tokens of arbitrary decimal

c) I also avoided adding the open zeppelin library and utilizing the SafeERC20 library for example, thinking to avoid dependencies since there weren’t any and also keeping the contract self sufficient, but features like Pausable, Initializable, and SafeERC20 transfers can be utilized from OpenZeppelin libraries instead making maintenance easier and safer.



Talking about things that I was unsure of -

i) I was unsure of the intended token decimal support model. The brief says all values are scaled to 1e18, but it does not explicitly talk about the token decimals. So I enforced a strict check on having 18 decimal places token. With more time, I would confirm what the intended system is and account for arbitrary token decimals if that was needed.

ii) I was also uncertain wether fee on transferring token should be supported for the base token. I ended up implementing this for the baseToken too since it’s more safe, but I would confirm and if it’s not necessary potentially remove this support to save gas.

iii) With more time, I would also spend more time with oracle data, and see if I could add more validations to the oracle answer

iv) I wrote a test to verify proxy upgrade to existing contract, but with more time I would have used OpenZepps upgrades plugin to double check and verify the storage layout, however much simple the update is.

v) I did my fixes primarily based on correctness and validity, but with more time I would consider gas savings and see if some hot paths could be more optimized.


I spent around 5 hours on this assignment that included writing these notes and thoughts down.
