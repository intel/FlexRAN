# FlexRAN 26.11 L1 Container

> [!IMPORTANT]
> This container image is intended for demonstration purposes only and is not intended for production use.
> To receive expanded security maintenance from Canonical for the Ubuntu base layer, follow the
> [Ubuntu Pro Dockerfile guide](https://documentation.ubuntu.com/pro-client/en/docs/howtoguides/enable_in_dockerfile/).
> Enabling Ubuntu Pro requires rebuilding the image.

## FlexRAN™ Software Reference Stack

Intel provides a vRAN reference architecture in the form of the FlexRAN™ software reference stack,
which demonstrates how to optimize VDU software implementations using Intel® C++ class libraries,
leveraging the Intel® Advanced Vector Extensions 512 (Intel® AVX-512) instruction set.

The multi-threaded design allows a single VDU software implementation to scale to meet the requirements of multiple deployment scenarios, from single small-cell deployments and optimized D-RAN deployments to large 5G C-RAN pooled deployments. The same software stack can support LTE, 5G narrowband and 5G massive MIMO deployments using the O-RAN 7.2x split.

The FlexRAN™ software reference solution framework is shown below:

![FlexRAN software reference solution framework](https://user-images.githubusercontent.com/94888960/199504629-afdf2518-f328-403d-8155-c38364d1d593.png)

## User Documentation

For detailed setup and operation procedures, refer to the
[FlexRAN L1 Container User Guide](USER_GUIDE.md).

The user guide covers:

- host and kernel prerequisites;
- container image selection;
- host preparation and L1 configuration;
- container startup, logging, shutdown, and troubleshooting;
- image build requirements, bill of materials, and build commands.
