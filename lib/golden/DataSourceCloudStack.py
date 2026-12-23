# Copyright 2026 ABLECLOUD. Apache-2.0.
"""Use the stock CloudStack network stage on ABLESTACK CELL guests."""
from cloudinit import dmi, sources
from cloudinit.sources.DataSourceCloudStack import DataSourceCloudStack as Base

class DataSourceCloudStack(Base):
    @staticmethod
    def ds_detect():
        return (dmi.read_dmi_data("system-product-name") == "ABLESTACK CELL Hypervisor"
                or Base.ds_detect())

def get_datasource_list(depends):
    return sources.list_from_depends(depends, [
        (DataSourceCloudStack, (sources.DEP_FILESYSTEM, sources.DEP_NETWORK)),
    ])

