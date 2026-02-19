VM_IP="192.168.33.10"
TEST_DOMAIN="example.com"

Vagrant.configure("2") do |config|
	config.vm.synced_folder ".", "/vagrant", type: "rsync"
	config.vm.box = "debian/trixie64"
	config.vm.hostname="testfoo"
	config.vm.network "private_network", ip: VM_IP

	config.vm.provision "shell",
		path: "provision.sh",
		env: {
			"VM_IP" => VM_IP,
			"TEST_DOMAIN" => TEST_DOMAIN,
		}
end
