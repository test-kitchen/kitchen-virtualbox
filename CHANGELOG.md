# Changelog

## [0.2.0](https://github.com/test-kitchen/kitchen-virtualbox/compare/v0.1.0...v0.2.0) (2026-12-07)


### Features

* attach blank VirtualBox test disks ([#23](https://github.com/test-kitchen/kitchen-virtualbox/issues/23)) ([da01486](https://github.com/test-kitchen/kitchen-virtualbox/commit/da014860d2c00c4b7e1a9495dd881e004126e283))
* clone registered VirtualBox VMs ([10a04b1](https://github.com/test-kitchen/kitchen-virtualbox/commit/10a04b1842e0b98b9830ef14a9421cc63ba0bac1))
* configure VirtualBox CPU and memory ([#20](https://github.com/test-kitchen/kitchen-virtualbox/issues/20)) ([2d9a92e](https://github.com/test-kitchen/kitchen-virtualbox/commit/2d9a92ef0ecf95aecf607530d1bc0b39cfa43428)), closes [#8](https://github.com/test-kitchen/kitchen-virtualbox/issues/8)
* configure VirtualBox VM networking ([#28](https://github.com/test-kitchen/kitchen-virtualbox/issues/28)) ([1ce3dfa](https://github.com/test-kitchen/kitchen-virtualbox/commit/1ce3dfa3cf7c3bed3ebcdf06a1e52cca3965ccf9))
* create linked VirtualBox clones ([f0ef0b7](https://github.com/test-kitchen/kitchen-virtualbox/commit/f0ef0b7ac0b4078bf7d965601ab3d8e9ca69039f))
* mount VirtualBox shared folders ([#21](https://github.com/test-kitchen/kitchen-virtualbox/issues/21)) ([c7a6a72](https://github.com/test-kitchen/kitchen-virtualbox/commit/c7a6a729a78b2b2ea8e4915191e43ffa9538cc2c))
* package stopped VirtualBox instances ([#26](https://github.com/test-kitchen/kitchen-virtualbox/issues/26)) ([c111afb](https://github.com/test-kitchen/kitchen-virtualbox/commit/c111afbc987ce21c5f16e2a798105d35345aaa12))
* report VirtualBox VM status and diagnostics ([#18](https://github.com/test-kitchen/kitchen-virtualbox/issues/18)) ([10622be](https://github.com/test-kitchen/kitchen-virtualbox/commit/10622bed0eaf2992f9f173b639b195dc73dad856))
* restore VirtualBox VM snapshots ([#27](https://github.com/test-kitchen/kitchen-virtualbox/issues/27)) ([dcf3be2](https://github.com/test-kitchen/kitchen-virtualbox/commit/dcf3be2af36a52f8ed961e3aa60e0ce309661442))
* support direct remote VirtualBox boxes ([#52](https://github.com/test-kitchen/kitchen-virtualbox/issues/52)) ([9eec200](https://github.com/test-kitchen/kitchen-virtualbox/commit/9eec2005ef98f919de938b61c496eb77886b20df))
* support WinRM on VirtualBox guests ([56eb2a1](https://github.com/test-kitchen/kitchen-virtualbox/commit/56eb2a134e37bf8b476fe23071286986a72743f6))


### Bug Fixes

* **ci:** pin the VirtualBox Windows smoke runner ([d1c088d](https://github.com/test-kitchen/kitchen-virtualbox/commit/d1c088d6ab2f5da93e8487371c4f609be0ca589b))
* **ci:** use RubyGems trusted publishing ([d602a3d](https://github.com/test-kitchen/kitchen-virtualbox/commit/d602a3d8f2297f73cc68c0b0f8a1fd11712bf1d0))
* **ci:** use shared RubyGems publisher ([7081a98](https://github.com/test-kitchen/kitchen-virtualbox/commit/7081a9838bde180bd6cbd60af116a20a1afcc72e))
* lock VirtualBox instance transitions ([#56](https://github.com/test-kitchen/kitchen-virtualbox/issues/56)) ([cddd0c6](https://github.com/test-kitchen/kitchen-virtualbox/commit/cddd0c6173d44a08fe0fab80e9beef3132d58d30))
* make VirtualBox box exports portable ([2ee4776](https://github.com/test-kitchen/kitchen-virtualbox/commit/2ee4776f31219034d53a9a9d2c184003cc1805f2))
* package BIOS VirtualBox guests ([69d57bc](https://github.com/test-kitchen/kitchen-virtualbox/commit/69d57bc421af0954548d2e5a6e8a9a2551705a98))
* reclaim verified relocated VirtualBox disks ([e227fd2](https://github.com/test-kitchen/kitchen-virtualbox/commit/e227fd2c5f5a9045dc68fe2ed5e02cce2d02b3d0))
* support Test Kitchen 5 ([#61](https://github.com/test-kitchen/kitchen-virtualbox/issues/61)) ([011077c](https://github.com/test-kitchen/kitchen-virtualbox/commit/011077ca6f0d6a704cc9e7cf599840c7fd549726))

## 0.1.0 (2026-11-26)


### Features

* add Apache smoke suites and gem publishing ([#2](https://github.com/test-kitchen/kitchen-virtualbox/issues/2)) ([3f1d1fd](https://github.com/test-kitchen/kitchen-virtualbox/commit/3f1d1fd505d11b7df11fd6b4211118531d8e2764))
* add VirtualBox driver for Test Kitchen ([57fca48](https://github.com/test-kitchen/kitchen-virtualbox/commit/57fca487ce1408c0afa5b46f2520ff1a7e9d7fc2))
