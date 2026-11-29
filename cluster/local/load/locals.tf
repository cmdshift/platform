locals {
  ports = {
    http  = 80
    https = 443
    k8s   = 6443
    apid  = 50000
  }
  health_targets = flatten([
    for _, services in var.hosts : [
      for name, service in services : "${service.private_ip}:${service.port}"
      if !can(regex("^smtp", name))
    ]
  ])
}
